//
//  PageTranslator+Batches.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import AidokuRunner
import Foundation

@available(iOS 18.0, *)
extension PageTranslator {
    /// Translates a downloaded chapter, as a batch or else page by page right away.
    /// Downloads are translated one after another, so many finished downloads don't recognize all their pages at once.
    func translateDownload(_ download: Download) async {
        let asBatch = AppSettings.reader.translateAheadAsBatches.get() && canTranslateAsBatch
        guard asBatch || canTranslateInBackground else { return }
        // of a chapter downloaded from several scanlators, only the first is translated
        let chapter = download.chapter
        if chapter.chapterNumber != nil || chapter.volumeNumber != nil {
            let number = "\(download.mangaIdentifier)|\(chapter.volumeNumber ?? -1)|\(chapter.chapterNumber ?? -1)"
            guard translatedDownloads.insert(number).inserted else { return }
        }
        let previous = downloadTask
        let task = Task {
            await previous?.value
            let pages = await Self.pages(of: download.chapter, manga: download.manga, source: nil)
            await translateChapter(pages, manga: download.manga, chapter: download.chapter, source: nil, asBatch: asBatch)
        }
        downloadTask = task
        await task.value
    }

    /// Translates the next chapter while reading, without downloading it, as a batch or else page by page right away.
    /// If it's opened before, its pages that aren't translated yet are translated by the reader instead.
    func translateNextChapter(_ chapter: AidokuRunner.Chapter, manga: AidokuRunner.Manga, source: AidokuRunner.Source?) {
        let asBatch = AppSettings.reader.translateAheadAsBatches.get() && canTranslateAsBatch
        guard asBatch || canTranslateInBackground else { return }
        submissionTask?.cancel()
        submissionTask = Task {
            let pages = await Self.pages(of: chapter, manga: manga, source: source)
            await translateChapter(pages, manga: manga, chapter: chapter, source: source, asBatch: asBatch)
        }
    }

    /// Whether chapters can be translated with the cloud model while not being read.
    private var canTranslateInBackground: Bool {
        !Self.apiKey.isEmpty
            && !isApiKeyInvalid
            && !Self.isOverMonthlyLimit
            && (!AppSettings.reader.translateAheadOnlyOnWifi.get() || Reachability.getConnectionType() == .wifi)
    }

    /// Whether pages can be translated with a Claude Message Batch now, which costs half as much and is usually done within an hour.
    private var canTranslateAsBatch: Bool {
        canTranslateInBackground && CloudTranslation.Provider(apiKey: Self.apiKey).hasBatches
    }

    /// The pages of a chapter like the reader gets them: downloaded, or else from the source.
    private static func pages(of chapter: AidokuRunner.Chapter, manga: AidokuRunner.Manga, source: AidokuRunner.Source?) async -> [Page] {
        let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
        let pages: [AidokuRunner.Page]
        if DownloadManager.shared.isChapterDownloaded(chapter: identifier) {
            pages = await DownloadManager.shared.getDownloadedPages(for: identifier)
        } else {
            do {
                pages = try await source?.getPageList(manga: manga, chapter: chapter) ?? []
            } catch {
                LogManager.logger.error("Page translation batch: pages didn't load: \(error)")
                pages = []
            }
        }
        return pages.map { $0.toOld(sourceId: manga.sourceKey, chapterId: chapter.key, language: chapter.language) }
    }

    /// Recognizes the text of the pages that aren't translated or waiting for a batch yet, and sends them as a batch,
    /// or else translates each page right away. The translations are stored for when the chapter is read.
    private func translateChapter(
        _ pages: [Page],
        manga runnerManga: AidokuRunner.Manga,
        chapter runnerChapter: AidokuRunner.Chapter,
        source: AidokuRunner.Source?,
        asBatch: Bool
    ) async {
        let apiKey = Self.apiKey
        let context = context
        let language = Self.language(runnerChapter.language)
        let target = context.target
        let manga = runnerManga.identifier
        let chapter = runnerChapter.key
        guard language.languageCode != target.languageCode, !submittingChapters.contains(chapter) else { return }
        submittingChapters.insert(chapter)
        defer {
            submittingChapters.remove(chapter)
            readChapters.remove(chapter)
        }

        let store = PageTranslationStore.shared
        let stored = await store.pages(manga: manga, chapter: chapter)
        let waiting = Set(await store.batches().filter { $0.manga == manga && $0.chapter == chapter }.flatMap(\.pages.keys))
        let replacedWords = await store.replacedWords(manga: manga, language: target.minimalIdentifier)
        let instructions = PageTranslationLayout.languageModelInstructions(
            source: language.languageCode?.identifier ?? "en",
            target: context.targetCode,
            extras: true
        )
        let model = CloudTranslation.model(apiKey: apiKey, quality: AppSettings.reader.translationQuality.get())
        let isContinuous = manga == context.manga ? context.isContinuous : runnerManga.viewer == .webtoon
        let pageStore = ReaderTemporaryPageStore()

        var requests: [(id: String, page: CloudTranslation.PageRequest)] = []
        var recognizedPages: [String: PageTranslationLayout.StoredPage] = [:]
        for page in pages where page.type == .imagePage && !page.isTextPage {
            // the reader was closed, or the chapter is read now and translated right away
            if Task.isCancelled || readChapters.contains(chapter) || !asBatch && !canTranslateInBackground {
                break
            }
            guard
                let key = Self.storageKey(page: page, language: target),
                stored[key] == nil,
                !waiting.contains(key),
                recognizedPages[key] == nil,
                let cgImage = await Self.loadImage(of: page, source: source, pageStore: pageStore)?.cgImage
            else { continue }
            var neighbors = PageNeighbors()
            if isContinuous {
                neighbors = await Self.neighbors(of: page, in: pages, source: source, pageStore: pageStore) ?? PageNeighbors()
            }
            let blocks = await Self.recognizeBlocks(
                in: cgImage,
                neighbors: neighbors,
                language: language,
                isRightToLeft: runnerManga.viewer == .rightToLeft
            )
            let texts = blocks.map(\.sourceText)
            guard !blocks.isEmpty, !Self.isWritten(in: target, texts) else { continue }
            let request = CloudTranslation.PageRequest(
                model: model,
                instructions: instructions,
                prompt: PageTranslationLayout.cloudImageNote + PageTranslationLayout.languageModelPrompt(
                    texts: texts,
                    context: [],
                    glossary: await self.glossary(manga: manga, language: target),
                    replacedWords: replacedWords
                ),
                jpegImage: await Self.jpegData(for: cgImage)
            )
            let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
            let recognized = PageTranslationLayout.StoredPage(blocks: blocks, sourceTexts: texts, translations: [], imageSize: imageSize)
            recognizedPages[key] = recognized
            if asBatch {
                requests.append((key, request))
            } else if let translated = await translated(recognized, request: request, apiKey: apiKey, manga: manga, language: target) {
                await store.save(translated, key: key, manga: manga, chapter: chapter)
            }
        }
        await pageStore.removeAll()
        guard asBatch, !requests.isEmpty, !Task.isCancelled, !readChapters.contains(chapter) else { return }

        do {
            let id = try await CloudTranslation.submitBatch(requests, apiKey: apiKey)
            let batch = PageTranslationStore.Batch(
                id: id,
                manga: manga,
                chapter: chapter,
                language: target.minimalIdentifier,
                pages: recognizedPages
            )
            await store.save(batch)
            if manga == self.manga {
                batchPages.formUnion(recognizedPages.keys.map { "\(chapter)|\($0)" })
            }
            checkBatches()
        } catch {
            handle(error, apiKey: apiKey)
        }
    }

    /// A recognized page translated with the cloud model right away; the new glossary entries are added.
    private func translated(
        _ page: PageTranslationLayout.StoredPage,
        request: CloudTranslation.PageRequest,
        apiKey: String,
        manga: MangaIdentifier,
        language: Locale.Language
    ) async -> PageTranslationLayout.StoredPage? {
        guard let answer = await translate(request, apiKey: apiKey) else { return nil }
        if let cost = answer.cost {
            Self.record(cost: cost)
        }
        let split = PageTranslationLayout.splitGlossary(answer.text)
        await addToGlossary(split.glossary, manga: manga, language: language)
        var page = page
        // bubbles the model skipped keep their text
        let parsed = PageTranslationLayout.parseAlignedLines(split.translations, texts: page.sourceTexts)
        page.translations = zip(parsed, page.sourceTexts).map { $0 ?? $1 }
        return page
    }

    /// Stores the translations of ended batches, checking every minute while there are batches and the app is open.
    func checkBatches() {
        guard batchTask == nil else { return }
        batchTask = Task {
            // OpenRouter keys can't check Claude batches
            while !Self.apiKey.isEmpty, CloudTranslation.Provider(apiKey: Self.apiKey).hasBatches, !isApiKeyInvalid {
                let batches = await PageTranslationStore.shared.batches()
                batchPages = Set(batches.filter { $0.manga == manga && !settledBatches.contains($0.id) }.flatMap { batch in
                    batch.pages.keys.map { "\(batch.chapter)|\($0)" }
                })
                guard !batches.isEmpty else { break }
                for batch in batches {
                    await finish(batch)
                }
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    break
                }
            }
            batchTask = nil
        }
    }

    /// Settles the batches of a chapter that's opened: their translations are stored if they've ended, otherwise they're
    /// stopped, so the pages are translated right away instead of after them. A chapter still being sent as a batch isn't sent.
    func settleBatches(of chapter: String, manga: MangaIdentifier) async {
        if submittingChapters.contains(chapter) {
            readChapters.insert(chapter)
        }
        if let task = settlingChapters[chapter] {
            await task.value
            return
        }
        let task = Task {
            let batches = await PageTranslationStore.shared.batches().filter {
                $0.manga == manga && $0.chapter == chapter && !settledBatches.contains($0.id)
            }
            for batch in batches {
                let hasEnded = await finish(batch)
                guard !hasEnded else { continue }
                // pages translated before it stopped are stored when it has ended
                settledBatches.insert(batch.id)
                batchPages.subtract(batch.pages.keys.map { "\(batch.chapter)|\($0)" })
                do {
                    try await CloudTranslation.cancelBatch(id: batch.id, apiKey: Self.apiKey)
                } catch {
                    handle(error, apiKey: Self.apiKey)
                }
            }
        }
        settlingChapters[chapter] = task
        await task.value
        settlingChapters[chapter] = nil
    }

    /// Stores the translations of a batch if it has ended, and returns whether it has.
    @discardableResult
    private func finish(_ batch: PageTranslationStore.Batch) async -> Bool {
        // the batches are checked every minute, and when their chapter is opened
        guard !finishingBatches.contains(batch.id) else { return false }
        finishingBatches.insert(batch.id)
        defer { finishingBatches.remove(batch.id) }
        let apiKey = Self.apiKey
        let answers: [String: CloudTranslation.Answer]
        do {
            guard let batchAnswers = try await CloudTranslation.batchAnswers(id: batch.id, apiKey: apiKey) else { return false }
            answers = batchAnswers
        } catch CloudTranslation.CloudTranslationError.notFound {
            // results are deleted after 29 days
            await PageTranslationStore.shared.remove(batch)
            return true
        } catch {
            handle(error, apiKey: apiKey)
            return false
        }

        let store = PageTranslationStore.shared
        // pages translated right away meanwhile keep their translations
        let stored = await store.pages(manga: batch.manga, chapter: batch.chapter)
        var pages: [String: PageTranslationLayout.StoredPage] = [:]
        var glossary: [String] = []
        for (id, answer) in answers {
            if let cost = answer.cost {
                // batches cost half as much
                Self.record(cost: cost / 2)
            }
            guard var page = batch.pages[id], stored[id] == nil else { continue }
            let split = PageTranslationLayout.splitGlossary(answer.text)
            glossary += split.glossary
            // bubbles the model skipped keep their text
            let parsed = PageTranslationLayout.parseAlignedLines(split.translations, texts: page.sourceTexts)
            page.translations = zip(parsed, page.sourceTexts).map { $0 ?? $1 }
            pages[id] = page
        }
        if !pages.isEmpty {
            await store.save(pages, manga: batch.manga, chapter: batch.chapter)
        }
        await addToGlossary(glossary, manga: batch.manga, language: Locale.Language(identifier: batch.language))
        await store.remove(batch)
        settledBatches.remove(batch.id)
        batchPages.subtract(batch.pages.keys.map { "\(batch.chapter)|\($0)" })
        return true
    }
}
