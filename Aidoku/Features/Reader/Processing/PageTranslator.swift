//
//  PageTranslator.swift
//  Aidoku
//
//  Created by atakan72 on 12/10/26.
//

import AidokuRunner
import CoreText
import FoundationModels
import NaturalLanguage
import Nuke
import SwiftUI
import Translation
import UIKit
import Vision

/// Translates the text of comic pages into the app's language: Vision OCR → group lines into bubbles
/// → Claude with an API key, otherwise Apple Intelligence (iOS 26+) or the Translation framework → erase and typeset.
@available(iOS 18.0, *)
@MainActor
@Observable
final class PageTranslator {
    static let shared = PageTranslator()

    /// How many pages of the chapter are translated ahead, while it's in progress.
    private(set) var progress: (done: Int, total: Int)?

    /// The language of the current chapter, and the app's language to translate into.
    private(set) var source = Locale.Language(identifier: "en")
    private(set) var target = PageTranslator.targetLanguage()
    /// Whether speech bubbles side by side are read from right to left (manga).
    private var rightToLeft = false
    /// Whether the pages are shown one below the other without gaps (webtoons), so lettering can be cut by the edge between two pages.
    private var isContinuous = false
    /// The pages of the chapters in the reader by chapter, and how to load them, for the neighbors of pages in a continuous reader.
    private var chapterPages: [String: [Page]] = [:]
    private var chapterSource: AidokuRunner.Source?
    private var chapterPageStore: ReaderTemporaryPageStore?
    /// The manga being read, to store its translations and glossary.
    private var manga: MangaIdentifier?
    private var glossary: [String] = []

    private struct Request {
        let id: Int
        let texts: [String]
    }

    private let cache = NSCache<NSString, UIImage>()
    // the originals of translated images are attached to them, for showing them from the context menu
    private static var originalKey: UInt8 = 0

    // pages are translated one at a time, newest request first, so fast page flips don't pile up work
    private var isTranslating = false
    private var waitingPages: [CheckedContinuation<Void, Never>] = []
    private var aheadTask: Task<Void, Never>?
    private var batchTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    // pages of the current manga waiting for a batch ("chapter|page"), and chapters being sent as batches,
    // whose pages show the original meanwhile
    private var batchPages: Set<String> = []
    private var submittingChapters: Set<String> = []
    private var chaptersShowingOriginals: Set<String> = []
    // pages whose lettering is already in the app's language, so they aren't recognized again
    private var untranslatedPages: Set<String> = []

    // translation requests are handed to the session provided by `PageTranslationSessionView`
    private var requests: AsyncStream<Request>.Continuation?
    private var pendingRequests: [Int: CheckedContinuation<[String]?, Never>] = [:]
    private var nextRequestId = 0
    private var sessionId = 0
    private var hasPromptedDownload = false
    private var hasLoggedModelAvailability = false
    private var hasLoggedLimit = false

    // recently translated lines, given to the language model so it knows the story so far
    private var recentTranslations: [(source: String, target: String)] = []

    init() {
        cache.totalCostLimit = 150 * 1024 * 1024
        Task.detached(priority: .background) {
            await PageTranslationStore.removeExpired()
        }
        checkBatches()
    }

    /// Sets the manga, language and reading mode of the chapter being read. Chapters without a language are taken as English.
    func configure(manga: MangaIdentifier, language: String?, readingMode: ReadingMode) {
        let source = Self.language(language)
        let target = Self.targetLanguage()
        let rightToLeft = readingMode == .rtl
        let isContinuous = readingMode == .webtoon || readingMode == .continuous
        if source != self.source || target != self.target || rightToLeft != self.rightToLeft || isContinuous != self.isContinuous {
            cache.removeAllObjects()
            untranslatedPages.removeAll()
        }
        if manga != self.manga {
            chapterPages.removeAll()
        }
        if manga != self.manga || target != self.target {
            glossary = PageTranslationStore.glossary(manga: manga, language: target.minimalIdentifier)
        }
        self.manga = manga
        self.source = source
        self.target = target
        self.rightToLeft = rightToLeft
        self.isContinuous = isContinuous
    }

    /// The language chosen to translate into, or else the app's language.
    private nonisolated static func targetLanguage() -> Locale.Language {
        let code = AppSettings.reader.translationLanguage.get()
        return Locale.Language(identifier: code.isEmpty ? Bundle.main.preferredLocalizations.first ?? "en" : code)
    }

    private static func language(_ code: String?) -> Locale.Language {
        Locale.Language(identifier: code.flatMap { $0 == "multi" ? nil : $0 } ?? "en")
    }

    private var sourceCode: String { source.languageCode?.identifier ?? "en" }
    private var targetCode: String { target.languageCode?.identifier ?? "en" }

    /// Cache key for a displayed page image. Page indices aren't reliable (often 0), so use the image source.
    private static func cacheKey(page: Page, image: UIImage) -> String {
        let source = page.imageURL
            ?? page.base64.map { String($0.hashValue) }
            ?? String(ObjectIdentifier(image).hashValue)
        return "\(page.chapterId)|\(page.zipURL ?? "")|\(source)|\(image.size.width)x\(image.size.height)"
    }

    /// Key of a page's translation into a language in the stored translations of its chapter,
    /// by its image source, which stays the same across launches.
    private static func storageKey(page: Page, language: Locale.Language) -> String? {
        let url = page.imageURL.flatMap { URL(string: $0) }
        // downloaded files are identified by name, as the app's directory can change
        // some sources tell pages apart only by the query
        guard
            let source = url.map({ $0.isFileURL ? $0.lastPathComponent : $0.path + ($0.query.map { "?\($0)" } ?? "") }) ?? page.base64
        else { return nil }
        return PageTranslationStore.fileName("\(language.minimalIdentifier)\n\(source)")
    }

    /// Returns the translated page, or nil if it couldn't be translated (the original should be shown).
    func translate(_ image: UIImage, page: Page) async -> UIImage? {
        let translated = await translatedImage(image, page: page)
        if let translated {
            objc_setAssociatedObject(translated, &Self.originalKey, image, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return translated
    }

    private func translatedImage(_ image: UIImage, page: Page) async -> UIImage? {
        let key = Self.cacheKey(page: page, image: image)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        guard
            image.imageOrientation == .up,
            let cgImage = image.cgImage,
            sourceCode != targetCode,
            !untranslatedPages.contains(key)
        else { return nil }

        await waitForTurn()
        defer { finishTurn() }
        // the page may have been flipped past or translated by another request in the meantime
        guard !Task.isCancelled else { return nil }
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }

        // once started, finish the page even if it's scrolled away or shown again,
        // so the work isn't thrown away and the result is cached for when it's shown
        let scale = image.scale
        return await Task {
            await self.translateUncached(cgImage, scale: scale, key: key, page: page)
        }.value
    }

    private func translateUncached(
        _ cgImage: CGImage,
        scale: CGFloat,
        key: String,
        page: Page
    ) async -> UIImage? {
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        let manga = manga
        let chapter = page.chapterId
        let storageKey = Self.storageKey(page: page, language: target)
        let stored = await Task.detached {
            guard let manga, let storageKey else { return nil as PageTranslationLayout.StoredPage? }
            return PageTranslationStore.pages(manga: manga, chapter: chapter)[storageKey]
        }.value

        let blocks: [PageTranslationLayout.Block]
        let texts: [String]
        let translations: [String]
        // a page recognized without its neighbors isn't stored or cached, so it's recognized again once they're known
        var isComplete = true
        // the same page may be shown at another size, e.g. when downloaded
        if let stored, let storedBlocks = stored.blocks(imageSize: imageSize) {
            blocks = storedBlocks
            texts = stored.sourceTexts
            translations = stored.translations
        } else {
            // pages waiting for a batch are translated when it has ended
            if submittingChapters.contains(chapter) {
                chaptersShowingOriginals.insert(chapter)
                return nil
            }
            if let storageKey, batchPages.contains("\(chapter)|\(storageKey)") {
                return nil
            }
            var neighbors: (previous: CGImage?, next: CGImage?) = (nil, nil)
            if isContinuous {
                let pages = chapterPages[chapter] ?? []
                if let found = await Self.neighbors(of: page, in: pages, source: chapterSource, pageStore: chapterPageStore) {
                    neighbors = found
                } else {
                    isComplete = false
                }
            }
            blocks = await Self.recognizeBlocks(in: cgImage, neighbors: neighbors, language: source, rightToLeft: rightToLeft)
            guard !blocks.isEmpty else { return nil }

            texts = blocks.map(\.sourceText)
            // chapters without a language (or of sources with several) are taken as English, but may be in the app's language
            guard !Self.isWritten(in: target, texts) else {
                untranslatedPages.insert(key)
                return nil
            }
            guard let result = await translate(texts, image: cgImage) else { return nil }
            translations = result
            if isComplete, let manga, let storageKey {
                let storedPage = PageTranslationLayout.StoredPage(
                    blocks: blocks,
                    sourceTexts: texts,
                    translations: translations,
                    imageSize: imageSize
                )
                await Task.detached {
                    PageTranslationStore.save(storedPage, key: storageKey, manga: manga, chapter: chapter)
                }.value
            }
        }
        guard translations.count == blocks.count, texts.count == blocks.count else { return nil }

        let locale = Locale(identifier: target.maximalIdentifier)
        let rendered = await Task.detached(priority: .userInitiated) {
            Self.render(cgImage, blocks: blocks, sourceTexts: texts, translations: translations, locale: locale)
        }.value
        guard let rendered else { return nil }
        let result = UIImage(cgImage: rendered, scale: scale, orientation: .up)

        if isComplete {
            // the original stays alive with it
            cache.setObject(result, forKey: key as NSString, cost: 2 * cgImage.bytesPerRow * cgImage.height)
        }
        return result
    }

    /// Translates the pages of the chapter being read in order, so they're ready when shown.
    func translateAhead(_ pages: [Page], source: AidokuRunner.Source?, pageStore: ReaderTemporaryPageStore) {
        stopTranslatingAhead()
        register(pages)
        chapterSource = source
        chapterPageStore = pageStore
        let pages = pages.filter { $0.type == .imagePage && !$0.isTextPage && $0.imageURL != nil }
        guard
            AppSettings.reader.translateChapterAhead.get(),
            !AppSettings.reader.translateAheadOnlyOnWifi.get() || Reachability.getConnectionType() == .wifi,
            !pages.isEmpty
        else { return }
        aheadTask = Task {
            for (index, page) in pages.enumerated() {
                progress = (index, pages.count)
                guard let image = await Self.loadImage(of: page, source: source, pageStore: pageStore) else { continue }
                guard !Task.isCancelled else { return }
                _ = await translate(image, page: page)
            }
            progress = nil
        }
    }

    func stopTranslatingAhead() {
        aheadTask?.cancel()
        aheadTask = nil
        progress = nil
    }

    /// Loads the image of a page like the reader does, so the translation fits the shown page.
    static func loadImage(of page: Page, source: AidokuRunner.Source?, pageStore: ReaderTemporaryPageStore) async -> UIImage? {
        let url: URL? = if let zipURL = page.zipURL.flatMap({ URL(string: $0) }), let path = page.imageURL {
            await pageStore.storeArchiveEntry(from: zipURL, path: path)
        } else {
            page.imageURL.flatMap { URL(string: $0) }
        }
        guard let url else { return nil }
        let request = await ReaderPageView.imageRequest(url: url, context: page.context, source: source)
        return try? await ImagePipeline.shared.image(for: request)
    }

    /// Keeps the pages of a chapter shown in the reader, e.g. one added before or after the current one in a continuous reader.
    func register(_ pages: [Page]) {
        for (chapter, pages) in Dictionary(grouping: pages, by: \.chapterId) {
            chapterPages[chapter] = pages
        }
    }

    /// The images of the pages before and after a page, or nil if the page isn't in the pages or a neighbor's image didn't load.
    private static func neighbors(
        of page: Page,
        in pages: [Page],
        source: AidokuRunner.Source?,
        pageStore: ReaderTemporaryPageStore?
    ) async -> (previous: CGImage?, next: CGImage?)? {
        guard let pageStore, let index = pages.firstIndex(of: page) else { return nil }
        func image(at index: Int) async -> CGImage?? {
            guard pages.indices.contains(index), pages[index].type == .imagePage, !pages[index].isTextPage else { return .some(nil) }
            guard let image = await loadImage(of: pages[index], source: source, pageStore: pageStore)?.cgImage else { return nil }
            return image
        }
        guard let previous = await image(at: index - 1), let next = await image(at: index + 1) else { return nil }
        return (previous, next)
    }

    private func waitForTurn() async {
        guard isTranslating else {
            isTranslating = true
            return
        }
        await withCheckedContinuation { continuation in
            waitingPages.append(continuation)
        }
    }

    private func finishTurn() {
        if let next = waitingPages.popLast() {
            next.resume()
        } else {
            isTranslating = false
        }
    }

    // MARK: - Translation Session

    /// Handles translation requests with the given session until the session's view disappears.
    func serve(_ session: TranslationSession) async {
        endSession()
        let sessionId = self.sessionId
        let availability = LanguageAvailability()
        let source = source

        switch await availability.status(from: source, to: target) {
            case .installed:
                break
            case .supported:
                // the first translation shows the system prompt to download the language, only ask once
                guard !hasPromptedDownload else { return }
                hasPromptedDownload = true
            default:
                return
        }
        guard sessionId == self.sessionId else { return }

        let (stream, continuation) = AsyncStream.makeStream(of: Request.self)
        requests = continuation

        for await request in stream {
            // the session must not be used after its view disappears
            guard sessionId == self.sessionId, !Task.isCancelled else { break }
            do {
                let responses = try await session.translations(from: request.texts.enumerated().map {
                    TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
                })
                var translations = request.texts
                for response in responses {
                    if let index = response.clientIdentifier.flatMap(Int.init), translations.indices.contains(index) {
                        translations[index] = response.targetText
                    }
                }
                pendingRequests.removeValue(forKey: request.id)?.resume(returning: translations)
            } catch {
                LogManager.logger.error("Page translation failed: \(error)")
                pendingRequests.removeValue(forKey: request.id)?.resume(returning: nil)
                // stop if the language download was declined or cancelled
                if await availability.status(from: source, to: target) != .installed {
                    break
                }
            }
        }

        if sessionId == self.sessionId {
            endSession()
        }
    }

    /// Stops using the current session; pending pages fall back to their originals.
    func endSession() {
        sessionId += 1
        requests?.finish()
        requests = nil
        for continuation in pendingRequests.values {
            continuation.resume(returning: nil)
        }
        pendingRequests.removeAll()
        cache.removeAllObjects()
        recentTranslations.removeAll()
    }

    /// Translates a page's bubbles together with Apple Intelligence, which gives much more natural results
    /// than translating each bubble on its own. Bubbles the model skipped are translated with the translation session.
    /// Returns nil if the model isn't available or gave no usable output.
    @available(iOS 26.0, *)
    private func translateWithLanguageModel(_ texts: [String]) async -> [String]? {
        // comics often contain violence, so allow transforming sensitive text (only applies to plain text output)
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard model.isAvailable, model.supportedLanguages.contains(where: { $0.languageCode == target.languageCode }) else {
            if !hasLoggedModelAvailability {
                hasLoggedModelAvailability = true
                LogManager.logger.info("Page translation: Apple Intelligence unavailable (\(model.availability)), using Translate")
            }
            return nil
        }

        let prompt = PageTranslationLayout.languageModelPrompt(texts: texts, context: recentTranslations)
        let instructions = PageTranslationLayout.languageModelInstructions(source: sourceCode, target: targetCode)
        let session = LanguageModelSession(model: model) {
            instructions
        }
        let output: String
        do {
            output = try await session.respond(options: GenerationOptions(samplingMode: .greedy)) {
                prompt
            }.content
        } catch {
            LogManager.logger.error("Page translation with language model failed: \(error)")
            return nil
        }

        return await complete(PageTranslationLayout.parseNumberedLines(output, count: texts.count), texts: texts, output: output)
    }

    /// Translates a page with Claude or an OpenRouter model if an API key is set, sending the page image along
    /// so the model can fix OCR mistakes and see who is speaking. Returns nil if there's no key or the request fails.
    private func translateWithCloudModel(_ texts: [String], image: CGImage) async -> [String]? {
        let apiKey = Self.apiKey
        guard !apiKey.isEmpty else { return nil }
        if isOverMonthlyLimit {
            if !hasLoggedLimit {
                hasLoggedLimit = true
                LogManager.logger.info("Page translation: monthly limit reached, translating on this device")
            }
            return nil
        }

        let prompt = PageTranslationLayout.cloudImageNote
            + PageTranslationLayout.languageModelPrompt(texts: texts, context: recentTranslations, glossary: glossary)
        let jpegImage = await Task.detached(priority: .userInitiated) {
            Self.jpegData(for: image)
        }.value
        guard let request = PageTranslationLayout.cloudRequest(
            apiKey: apiKey,
            model: PageTranslationLayout.cloudModel(apiKey: apiKey, best: AppSettings.reader.translationQuality.get() == .best),
            instructions: PageTranslationLayout.languageModelInstructions(source: sourceCode, target: targetCode, extras: true),
            prompt: prompt,
            jpegImage: jpegImage
        ) else { return nil }

        let output: String
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard
                (response as? HTTPURLResponse)?.statusCode == 200,
                let result = PageTranslationLayout.cloudResponse(data)
            else {
                LogManager.logger.error("Page translation with cloud model failed: \(String(bytes: data.prefix(300), encoding: .utf8) ?? "")")
                return nil
            }
            output = result.text
            if let cost = result.cost {
                record(cost: cost)
            }
        } catch {
            LogManager.logger.error("Page translation with cloud model failed: \(error)")
            return nil
        }
        let split = PageTranslationLayout.splitGlossary(output)
        if !split.glossary.isEmpty, let manga {
            glossary = PageTranslationLayout.mergeGlossary(glossary, with: split.glossary)
            let glossary = glossary
            let language = target.minimalIdentifier
            await Task.detached {
                PageTranslationStore.save(glossary: glossary, manga: manga, language: language)
            }.value
        }
        return await complete(
            PageTranslationLayout.parseNumberedLines(split.translations, count: texts.count),
            texts: texts,
            output: output
        )
    }

    /// The API key for cloud translation, empty if there's none.
    private static var apiKey: String {
        AppSettings.reader.translationApiToken.get().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isOverMonthlyLimit: Bool {
        let limit = AppSettings.reader.translationMonthlyLimit.get()
        return limit > 0 && monthCost >= Double(limit)
    }

    /// What cloud translations cost this month.
    private var monthCost: Double {
        AppSettings.reader.translationCostMonth.get() == PageTranslationCostView.currentMonth
            ? AppSettings.reader.translationMonthCost.get()
            : 0
    }

    /// Adds the cost of a translated page to the statistics.
    private func record(cost: Double) {
        AppSettings.reader.translationCost.set(AppSettings.reader.translationCost.get() + cost)
        AppSettings.reader.translationCostPages.set(AppSettings.reader.translationCostPages.get() + 1)
        AppSettings.reader.translationMonthCost.set(monthCost + cost)
        AppSettings.reader.translationCostMonth.set(PageTranslationCostView.currentMonth)
    }

    /// Fills in bubbles the model skipped with the translation session and remembers the page as context.
    /// Returns nil if the model translated none of the bubbles.
    private func complete(_ parsed: [String?], texts: [String], output: String) async -> [String]? {
        let missing = parsed.indices.filter { parsed[$0] == nil }
        guard missing.count < texts.count else {
            LogManager.logger.error("Page translation: unexpected language model output: \(output.prefix(200))")
            return nil
        }
        var translations = zip(parsed, texts).map { $0 ?? $1 }
        if !missing.isEmpty, let fallback = await translate(missing.map { texts[$0] }), fallback.count == missing.count {
            for (index, translation) in zip(missing, fallback) {
                translations[index] = translation
            }
        }
        recentTranslations = Array((recentTranslations + zip(texts, translations).map { (source: $0, target: $1) }).suffix(12))
        return translations
    }

    /// Translates the texts of a page with the best available model.
    private func translate(_ texts: [String], image: CGImage) async -> [String]? {
        if let result = await translateWithCloudModel(texts, image: image) {
            return result
        } else if #available(iOS 26.0, *), let result = await translateWithLanguageModel(texts) {
            return result
        } else {
            return await translate(texts)
        }
    }

    private func translate(_ texts: [String]) async -> [String]? {
        guard let requests else { return nil }
        nextRequestId += 1
        let id = nextRequestId
        return await withCheckedContinuation { continuation in
            pendingRequests[id] = continuation
            requests.yield(Request(id: id, texts: texts))
        }
    }
}

// MARK: - OCR

@available(iOS 18.0, *)
extension PageTranslator {
    /// The page as JPEG, scaled down to a size at which the lettering is still easy to read for the model.
    private nonisolated static func jpegData(for cgImage: CGImage) -> Data? {
        let longEdge = CGFloat(max(cgImage.width, cgImage.height))
        let scale = min(1, 1568 / longEdge)
        let size = CGSize(width: (CGFloat(cgImage.width) * scale).rounded(), height: (CGFloat(cgImage.height) * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Recognizes the text blocks of a page. In a continuous reader, lettering can be cut by the edge between two pages,
    /// so the page is recognized together with the adjoining parts of its neighbors: blocks cut by its edges are then whole,
    /// with coordinates outside the page. Each of the two pages erases its part, and the one with the block's center translates it.
    private nonisolated static func recognizeBlocks(
        in pageImage: CGImage,
        neighbors: (previous: CGImage?, next: CGImage?) = (nil, nil),
        language: Locale.Language,
        rightToLeft: Bool
    ) async -> [PageTranslationLayout.Block] {
        let (cgImage, top) = stitched(pageImage, previous: neighbors.previous, next: neighbors.next)
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)

        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        if let recognitionLanguage = PageTranslationLayout.recognitionLanguage(for: language, supported: request.supportedRecognitionLanguages) {
            request.recognitionLanguages = [recognitionLanguage]
            request.usesLanguageCorrection = true
        } else {
            // Vision can't read every language (e.g. Indonesian or Turkish): it then uses the closest of its own,
            // without correcting the words into that language
            request.automaticallyDetectsLanguage = true
            request.usesLanguageCorrection = false
        }

        /// The plausible lines of observations in a part of the image.
        func lines(_ observations: [RecognizedTextObservation], in part: CGRect) -> [(line: PageTranslationLayout.Line, confidence: Float)] {
            observations.compactMap { observation -> (line: PageTranslationLayout.Line, confidence: Float)? in
                guard
                    let candidate = observation.topCandidates(1).first,
                    case let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines),
                    !text.isEmpty
                else { return nil }
                let line = PageTranslationLayout.Line(
                    text: text,
                    rect: PageTranslationLayout.imageRect(fromNormalized: observation.boundingBox.cgRect, imageSize: part.size)
                        .offsetBy(dx: part.minX, dy: part.minY)
                )
                guard PageTranslationLayout.isPlausible(line) else { return nil }
                return (line, candidate.confidence)
            }
        }
        var recognized: [(line: PageTranslationLayout.Line, confidence: Float)] = []
        var detected: [CGRect] = []
        // webtoon strips are read in overlapping parts, see `recognitionParts`
        for part in PageTranslationLayout.recognitionParts(imageSize: imageSize) {
            guard let image = cgImage.cropping(to: part.rect) else { continue }
            var partRequest = request
            // allow small lettering on tall pages (default is 1/32 of the image height), down to about 1% of the width
            partRequest.minimumTextHeightFraction = Float(min(1 / 32, max(8, 0.011 * imageSize.width) / part.rect.height))
            let observations: [RecognizedTextObservation]
            do {
                observations = try await partRequest.perform(on: image)
            } catch {
                LogManager.logger.error("Page translation OCR failed: \(error)")
                return []
            }
            recognized += lines(observations, in: part.rect).filter { part.core.contains($0.line.rect.midY) }
            detected += ((try? await DetectTextRectanglesRequest().perform(on: image)) ?? [])
                .map {
                    PageTranslationLayout.imageRect(fromNormalized: $0.boundingBox.cgRect, imageSize: part.rect.size)
                        .offsetBy(dx: part.rect.minX, dy: part.rect.minY)
                }
                .filter { part.core.contains($0.midY) }
        }

        // stylized lettering is often only read on its own: text found where no line was read is read again, cut out
        let missed = detected.filter { rect in
            rect.height >= 0.01 * imageSize.width && !recognized.contains { $0.line.rect.intersects(rect) }
        }
        for part in PageTranslationLayout.textRegions(missed, in: CGRect(origin: .zero, size: imageSize)).prefix(6) {
            guard let image = cgImage.cropping(to: part) else { continue }
            var partRequest = request
            partRequest.minimumTextHeightFraction = 1 / 32
            guard let partObservations = try? await partRequest.perform(on: image) else { continue }
            let found = lines(partObservations, in: part).filter {
                $0.confidence >= 0.5 && $0.line.text.filter(\.isLetter).count >= 2
                    && !recognized.map(\.line.rect).contains(where: $0.line.rect.intersects)
            }
            recognized += found
        }
        let blocks = PageTranslationLayout.blocks(from: PageTranslationLayout.keptLines(recognized))
            .filter { $0.text.filter(\.isLetter).count >= 2 }
            .map { $0.offsetBy(dy: -CGFloat(top)) }
            .filter { $0.rect.maxY > 0 && $0.rect.minY < CGFloat(pageImage.height) }
        return PageTranslationLayout.readingOrder(blocks, rightToLeft: rightToLeft)
    }

    /// Whether recognized text is clearly in the given language, like a page that doesn't need translating.
    /// Little text (e.g. a few sound effects) can't tell, and counts as not in the language.
    private nonisolated static func isWritten(in language: Locale.Language, _ texts: [String]) -> Bool {
        let text = texts.joined(separator: "\n")
        guard text.filter(\.isLetter).count >= 20 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard
            let dominant = recognizer.dominantLanguage,
            Locale.Language(identifier: dominant.rawValue).languageCode == language.languageCode
        else { return false }
        return (recognizer.languageHypotheses(withMaximum: 1)[dominant] ?? 0) >= 0.7
    }

    /// The image with up to half its width of the images above and below it, scaled to its width like in the reader,
    /// and the height of the part above.
    private nonisolated static func stitched(_ image: CGImage, previous: CGImage?, next: CGImage?) -> (image: CGImage, top: Int) {
        let width = image.width
        func scaledHeight(_ neighbor: CGImage) -> Int {
            Int((Double(neighbor.height) * Double(width) / Double(neighbor.width)).rounded())
        }
        let top = previous.map { min(scaledHeight($0), width / 2) } ?? 0
        let bottom = next.map { min(scaledHeight($0), width / 2) } ?? 0
        guard
            top + bottom > 0,
            let context = CGContext(
                data: nil,
                width: width,
                height: top + image.height + bottom,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { return (image, 0) }
        // drawn from the bottom up: the top of the next image, the image, and the bottom of the previous one
        if let next {
            context.draw(next, in: CGRect(x: 0, y: bottom - scaledHeight(next), width: width, height: scaledHeight(next)))
        }
        context.draw(image, in: CGRect(x: 0, y: bottom, width: width, height: image.height))
        if let previous {
            context.draw(previous, in: CGRect(x: 0, y: bottom + image.height, width: width, height: scaledHeight(previous)))
        }
        return context.makeImage().map { ($0, top) } ?? (image, 0)
    }
}

// MARK: - Batches

@available(iOS 18.0, *)
extension PageTranslator {
    /// Translates a downloaded chapter as a batch.
    /// Downloads are sent one after another, so many finished downloads don't recognize all their pages at once.
    func translateDownload(_ download: Download) async {
        guard canTranslateAsBatch else { return }
        let previous = downloadTask
        let task = Task {
            await previous?.value
            let pages = await Self.pages(of: download.chapter, manga: download.manga, source: nil)
            await submitBatch(pages, manga: download.manga, chapter: download.chapter, source: nil)
        }
        downloadTask = task
        await task.value
    }

    /// Translates the next chapter as a batch while reading, without downloading it, and the chapter being read too
    /// if it isn't translated right away. Until a batch has ended, its pages show the original.
    func translateAsBatches(
        _ pages: [Page],
        chapter: AidokuRunner.Chapter,
        next: AidokuRunner.Chapter?,
        manga: AidokuRunner.Manga,
        source: AidokuRunner.Source?
    ) async {
        guard canTranslateAsBatch else { return }
        if !AppSettings.reader.translateChapterAhead.get() {
            await submitBatch(pages, manga: manga, chapter: chapter, source: source)
        }
        if let next {
            await submitBatch(await Self.pages(of: next, manga: manga, source: source), manga: manga, chapter: next, source: source)
        }
    }

    /// Whether pages can be translated with a Claude Message Batch now, which costs half as much and is usually done within an hour.
    private var canTranslateAsBatch: Bool {
        let apiKey = Self.apiKey
        return !apiKey.isEmpty
            && !apiKey.hasPrefix("sk-or-") // OpenRouter has no batches
            && !isOverMonthlyLimit
            && (!AppSettings.reader.translateAheadOnlyOnWifi.get() || Reachability.getConnectionType() == .wifi)
    }

    /// The pages of a chapter like the reader gets them: downloaded, or else from the source.
    private static func pages(of chapter: AidokuRunner.Chapter, manga: AidokuRunner.Manga, source: AidokuRunner.Source?) async -> [Page] {
        let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
        let pages: [AidokuRunner.Page]
        if DownloadManager.shared.isChapterDownloaded(chapter: identifier) {
            pages = await DownloadManager.shared.getDownloadedPages(for: identifier)
        } else {
            pages = (try? await source?.getPageList(manga: manga, chapter: chapter)) ?? []
        }
        return pages.map { $0.toOld(sourceId: manga.sourceKey, chapterId: chapter.key, language: chapter.language) }
    }

    /// Recognizes the text of the pages that aren't translated or waiting for a batch yet, and sends them as a batch.
    /// The translations are stored for when the chapter is read.
    private func submitBatch(
        _ pages: [Page],
        manga runnerManga: AidokuRunner.Manga,
        chapter runnerChapter: AidokuRunner.Chapter,
        source: AidokuRunner.Source?
    ) async {
        let apiKey = Self.apiKey
        let language = Self.language(runnerChapter.language)
        let manga = runnerManga.identifier
        let chapter = runnerChapter.key
        guard language.languageCode != target.languageCode, !submittingChapters.contains(chapter) else { return }
        submittingChapters.insert(chapter)
        var isSubmitted = false
        defer {
            submittingChapters.remove(chapter)
            // pages shown meanwhile can be translated right away if the batch couldn't be sent
            if chaptersShowingOriginals.remove(chapter) != nil && !isSubmitted {
                NotificationCenter.default.post(name: .pageTranslationBatchEnded, object: chapter)
            }
        }

        let (stored, batches) = await Task.detached {
            (PageTranslationStore.pages(manga: manga, chapter: chapter), PageTranslationStore.batches())
        }.value
        let waiting = Set(batches.filter { $0.manga == manga && $0.chapter == chapter }.flatMap(\.pages.keys))
        let glossary = manga == self.manga ? glossary : PageTranslationStore.glossary(manga: manga, language: target.minimalIdentifier)
        let instructions = PageTranslationLayout.languageModelInstructions(
            source: language.languageCode?.identifier ?? "en",
            target: targetCode,
            extras: true
        )
        let model = PageTranslationLayout.cloudModel(apiKey: apiKey, best: AppSettings.reader.translationQuality.get() == .best)
        let pageStore = ReaderTemporaryPageStore()

        var requests: [(id: String, request: URLRequest)] = []
        var recognizedPages: [String: PageTranslationLayout.StoredPage] = [:]
        let isContinuous = manga == self.manga ? isContinuous : runnerManga.viewer == .webtoon
        for page in pages where page.type == .imagePage && !page.isTextPage {
            guard
                let key = Self.storageKey(page: page, language: target),
                stored[key] == nil,
                !waiting.contains(key),
                recognizedPages[key] == nil,
                let cgImage = await Self.loadImage(of: page, source: source, pageStore: pageStore)?.cgImage
            else { continue }
            var neighbors: (previous: CGImage?, next: CGImage?) = (nil, nil)
            if isContinuous {
                neighbors = await Self.neighbors(of: page, in: pages, source: source, pageStore: pageStore) ?? (nil, nil)
            }
            let blocks = await Self.recognizeBlocks(
                in: cgImage,
                neighbors: neighbors,
                language: language,
                rightToLeft: runnerManga.viewer == .rightToLeft
            )
            let texts = blocks.map(\.sourceText)
            let jpegImage = await Task.detached {
                Self.jpegData(for: cgImage)
            }.value
            guard !blocks.isEmpty, !Self.isWritten(in: target, texts), let request = PageTranslationLayout.cloudRequest(
                apiKey: apiKey,
                model: model,
                instructions: instructions,
                prompt: PageTranslationLayout.cloudImageNote
                    + PageTranslationLayout.languageModelPrompt(texts: texts, context: [], glossary: glossary),
                jpegImage: jpegImage
            ) else { continue }
            requests.append((key, request))
            let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
            recognizedPages[key] = .init(blocks: blocks, sourceTexts: texts, translations: [], imageSize: imageSize)
        }
        await pageStore.removeAll()
        guard let request = PageTranslationLayout.cloudBatchRequest(apiKey: apiKey, requests: requests) else { return }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard
                (response as? HTTPURLResponse)?.statusCode == 200,
                let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["id"] as? String
            else {
                LogManager.logger.error("Page translation batch failed: \(String(bytes: data.prefix(300), encoding: .utf8) ?? "")")
                return
            }
            let batch = PageTranslationStore.Batch(id: id, manga: manga, chapter: chapter, pages: recognizedPages)
            await Task.detached {
                PageTranslationStore.save(batch)
            }.value
            isSubmitted = true
            if manga == self.manga {
                batchPages.formUnion(recognizedPages.keys.map { "\(chapter)|\($0)" })
            }
            checkBatches()
        } catch {
            LogManager.logger.error("Page translation batch failed: \(error)")
        }
    }

    /// Stores the translations of ended batches, checking every minute while there are batches and the app is open.
    func checkBatches() {
        guard batchTask == nil else { return }
        batchTask = Task {
            // OpenRouter keys can't check Claude batches
            while !Self.apiKey.isEmpty, !Self.apiKey.hasPrefix("sk-or-") {
                let batches = await Task.detached {
                    PageTranslationStore.batches()
                }.value
                batchPages = Set(batches.filter { $0.manga == manga }.flatMap { batch in
                    batch.pages.keys.map { "\(batch.chapter)|\($0)" }
                })
                guard !batches.isEmpty else { break }
                for batch in batches {
                    await finish(batch)
                }
                try? await Task.sleep(for: .seconds(60))
            }
            batchTask = nil
        }
    }

    private func finish(_ batch: PageTranslationStore.Batch) async {
        let apiKey = Self.apiKey
        guard let url = URL(string: "https://api.anthropic.com/v1/messages/batches/\(batch.id)") else { return }
        let results: Data
        do {
            let (status, response) = try await URLSession.shared.data(for: PageTranslationLayout.anthropicRequest(apiKey: apiKey, url: url))
            switch (response as? HTTPURLResponse)?.statusCode {
                case 200:
                    guard let resultsURL = PageTranslationLayout.cloudBatchResultsURL(status) else { return }
                    let request = PageTranslationLayout.anthropicRequest(apiKey: apiKey, url: resultsURL)
                    let (data, resultsResponse) = try await URLSession.shared.data(for: request)
                    // try again on the next check
                    guard (resultsResponse as? HTTPURLResponse)?.statusCode == 200 else { return }
                    results = data
                case 404:
                    // results are deleted after 29 days
                    PageTranslationStore.remove(batch)
                    return
                default:
                    return
            }
        } catch {
            LogManager.logger.error("Page translation batch check failed: \(error)")
            return
        }

        var glossary = batch.manga == manga ? glossary : PageTranslationStore.glossary(manga: batch.manga, language: target.minimalIdentifier)
        for (id, data) in PageTranslationLayout.cloudBatchResults(results) {
            guard var page = batch.pages[id], let response = PageTranslationLayout.cloudResponse(data) else { continue }
            let split = PageTranslationLayout.splitGlossary(response.text)
            glossary = PageTranslationLayout.mergeGlossary(glossary, with: split.glossary)
            // bubbles the model skipped keep their text
            let parsed = PageTranslationLayout.parseNumberedLines(split.translations, count: page.sourceTexts.count)
            page.translations = zip(parsed, page.sourceTexts).map { $0 ?? $1 }
            if let cost = response.cost {
                // batches cost half as much
                record(cost: cost / 2)
            }
            await Task.detached {
                PageTranslationStore.save(page, key: id, manga: batch.manga, chapter: batch.chapter)
            }.value
        }
        let finalGlossary = glossary
        let language = target.minimalIdentifier
        await Task.detached {
            PageTranslationStore.save(glossary: finalGlossary, manga: batch.manga, language: language)
            PageTranslationStore.remove(batch)
        }.value
        if batch.manga == manga {
            self.glossary = glossary
            batchPages.subtract(batch.pages.keys.map { "\(batch.chapter)|\($0)" })
            NotificationCenter.default.post(name: .pageTranslationBatchEnded, object: batch.chapter)
        }
    }
}

// MARK: - Context Menu

@available(iOS 18.0, *)
extension PageTranslator {
    /// Context menu actions for a shown page: show the original or the translation, and fix the translation of the bubble
    /// at the point (in fractions of the page size). `setImage` shows another image of the page.
    func contextMenu(
        page: Page,
        image: UIImage,
        point: CGPoint,
        presenter: UIViewController,
        setImage: @escaping @MainActor (UIImage) -> Void
    ) -> UIMenu? {
        // split pages are cut from the translated page
        guard page.image == nil, sourceCode != targetCode else { return nil }
        guard let original = objc_getAssociatedObject(image, &Self.originalKey) as? UIImage else {
            let translateAction = UIAction(title: NSLocalizedString("SHOW_TRANSLATION"), image: UIImage(systemName: "translate")) { _ in
                Task {
                    if let translated = await self.translate(image, page: page) {
                        setImage(translated)
                    }
                }
            }
            return UIMenu(options: .displayInline, children: [translateAction])
        }

        var actions = [
            UIAction(title: NSLocalizedString("SHOW_ORIGINAL"), image: UIImage(systemName: "eye")) { _ in
                setImage(original)
            }
        ]
        if AppSettings.reader.translationEditing.get(), let bubble = bubble(at: point, page: page) {
            let setTranslation: @MainActor (String?) -> Void = { text in
                Task {
                    if let translated = await self.changeTranslation(of: bubble.index, to: text, page: page, original: original) {
                        setImage(translated)
                    }
                }
            }
            actions.append(UIAction(title: NSLocalizedString("RETRANSLATE_BUBBLE"), image: UIImage(systemName: "arrow.clockwise")) { _ in
                setTranslation(nil)
            })
            actions.append(UIAction(title: NSLocalizedString("EDIT_TRANSLATION"), image: UIImage(systemName: "pencil")) { _ in
                let alert = UIAlertController(
                    title: NSLocalizedString("EDIT_TRANSLATION"),
                    message: bubble.page.sourceTexts[bubble.index],
                    preferredStyle: .alert
                )
                alert.addTextField { $0.text = bubble.page.translations[bubble.index] }
                alert.addAction(UIAlertAction(title: NSLocalizedString("CANCEL"), style: .cancel))
                alert.addAction(UIAlertAction(title: NSLocalizedString("SAVE"), style: .default) { [weak alert] _ in
                    setTranslation(alert?.textFields?.first?.text ?? "")
                })
                presenter.present(alert, animated: true)
            })
        }
        return UIMenu(options: .displayInline, children: actions)
    }

    /// The stored page and the index of the bubble at a point of the page, in fractions of its size.
    private func bubble(at point: CGPoint, page: Page) -> (index: Int, page: PageTranslationLayout.StoredPage)? {
        guard
            let manga,
            let key = Self.storageKey(page: page, language: target),
            let stored = PageTranslationStore.pages(manga: manga, chapter: page.chapterId)[key],
            // the bubble is a bit larger than its text; lettering cut by the page's edge counts on the page with its center
            let index = stored.blocks.firstIndex(where: {
                (0...1).contains($0.rect.midY) && $0.rect.insetBy(dx: -0.03, dy: -0.02).contains(point)
            })
        else { return nil }
        return (index, stored)
    }

    /// Sets the translation of a bubble to the text, or translates it again if the text is nil,
    /// and returns the page rendered with the new translation.
    private func changeTranslation(of index: Int, to text: String?, page: Page, original: UIImage) async -> UIImage? {
        guard
            let manga,
            let key = Self.storageKey(page: page, language: target),
            let cgImage = original.cgImage,
            var stored = PageTranslationStore.pages(manga: manga, chapter: page.chapterId)[key],
            stored.translations.indices.contains(index)
        else { return nil }
        if let text {
            stored.translations[index] = text
        } else if let translation = await translate([stored.sourceTexts[index]], image: cgImage)?.first {
            stored.translations[index] = translation
        } else {
            return nil
        }
        PageTranslationStore.save(stored, key: key, manga: manga, chapter: page.chapterId)
        cache.removeObject(forKey: Self.cacheKey(page: page, image: original) as NSString)
        return await translate(original, page: page)
    }
}

// MARK: - Rendering

/// The pixels of a bitmap context, with the first row at the top.
private struct Bitmap {
    let pixels: UnsafeMutablePointer<UInt8>
    let width: Int
    let height: Int
    let bytesPerRow: Int

    func color(_ x: Int, _ y: Int) -> PageTranslationLayout.RGB {
        let offset = pixelOffset(x, y)
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
    }

    func setColor(_ x: Int, _ y: Int, _ color: PageTranslationLayout.RGB) {
        let offset = pixelOffset(x, y)
        pixels[offset] = color.0
        pixels[offset + 1] = color.1
        pixels[offset + 2] = color.2
        pixels[offset + 3] = 255
    }

    private func pixelOffset(_ x: Int, _ y: Int) -> Int {
        min(max(y, 0), height - 1) * bytesPerRow + min(max(x, 0), width - 1) * 4
    }
}

/// The result of erasing a text block's lettering, in a window of the page around it.
private struct Erasure {
    var window: CGRect
    /// The original lettering, one value per pixel of the window.
    var ink: [Bool]
    var inkColor: PageTranslationLayout.RGB?
    /// The color at the bottom of lettering shaded from `inkColor` at the top to another color.
    var bottomInkColor: PageTranslationLayout.RGB?
    /// The inside of the speech bubble around the text, if there's one.
    var bubbleArea: CGRect?
    /// Whether the bubble is a rectangle, i.e. a narration box.
    var isBox = false
}

/// What a text block is, told apart by rules, to letter it like comics do.
private enum LetteringKind {
    case dialogue
    /// Lettering with an exclamation mark that's large or outside a bubble.
    case shout
    /// Text in a rectangular box.
    case narration
}

/// A font like the original lettering: a bundled comic font (SIL Open Font License), or a system font variant.
@available(iOS 16.0, *)
private struct FontStyle {
    var name: String?
    var width: UIFont.Width = .standard
    var weight: UIFont.Weight = .bold
    var isItalic = false
    /// A slant for fonts without an italic, as `NSAttributedString.Key.obliqueness`.
    var obliqueness: CGFloat = 0
    /// An outline in the text color, in percent of the font size, for lettering heavier than the font.
    var extraWeight: CGFloat = 0

    /// Makes the style italic, or slants it by `slant` (shear in pixels per pixel) if the font has no italic.
    mutating func italicize(slant: Double) {
        switch name {
            case "ComicNeue-Bold", "ComicNeue-BoldItalic": name = "ComicNeue-BoldItalic"
            case nil: isItalic = true
            default: obliqueness = min(slant, 0.35) // Bangers has no italic
        }
    }

    func font(ofSize size: CGFloat) -> UIFont {
        let font = name.flatMap { UIFont(name: $0, size: size) } ?? UIFont.systemFont(ofSize: size, weight: weight, width: width)
        guard
            isItalic,
            let italic = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic))
        else { return font }
        return UIFont(descriptor: italic, size: size)
    }
}

private struct DrawnText {
    var text: NSString
    var rect: CGRect
    var attributes: [NSAttributedString.Key: Any]
    /// The color of an outline around the text, for text on artwork.
    var outline: UIColor?
    /// The color at the bottom of text shaded from its color at the top.
    var bottomColor: UIColor?
}

@available(iOS 18.0, *)
extension PageTranslator {
    /// Registers the bundled lettering fonts for this process, once.
    private nonisolated static let registerFonts: Void = {
        for name in ["ComicNeue-Bold", "ComicNeue-BoldItalic", "Bangers-Regular"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }()

    private nonisolated static func render(
        _ cgImage: CGImage,
        blocks: [PageTranslationLayout.Block],
        sourceTexts: [String],
        translations: [String],
        locale: Locale
    ) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        // the original lettering is erased directly in the pixels, then the translations are drawn on top
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let data = context.data
        else { return nil }
        // drawn unflipped, the first row in memory is the top of the image
        context.draw(cgImage, in: bounds)
        let bitmap = Bitmap(
            pixels: data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height),
            width: width,
            height: height,
            bytesPerRow: context.bytesPerRow
        )

        _ = Self.registerFonts
        let lineHeights = blocks.map(\.lineHeight).sorted()
        let medianLineHeight = lineHeights.isEmpty ? 0 : lineHeights[lineHeights.count / 2]

        let translationAreas = PageTranslationLayout.translationAreas(blocks: blocks, translations: translations)
        var texts: [DrawnText] = []
        for (index, block) in blocks.enumerated() {
            let (marks, unmarked) = PageTranslationLayout.letteringMarks(translations[index])
            var translation = unmarked.trimmingCharacters(in: .whitespacesAndNewlines)
            // lettering cut by the edge to the next or previous page is translated on the page with its center
            let isTranslatedHere = bounds.contains(CGPoint(x: block.rect.midX, y: block.rect.midY))
            // sound effects are part of the artwork, so like scanlations, keep them and add a small translation below
            if let soundEffect = PageTranslationLayout.soundEffect(translation) {
                translation = soundEffect
                guard
                    isTranslatedHere,
                    !translation.isEmpty,
                    translation.caseInsensitiveCompare(sourceTexts[index]) != .orderedSame
                else { continue }
                let fontSize = PageTranslationLayout.minimumFontSize(imageWidth: bounds.width) * 1.2
                let width = max(block.rect.width, bounds.width / 4)
                var area = CGRect(x: block.rect.midX - width / 2, y: block.rect.maxY, width: width, height: 3 * fontSize)
                if area.maxY > bounds.maxY {
                    area.origin.y = block.rect.minY - area.height
                }
                area.origin.x = min(max(area.minX, 0), bounds.maxX - area.width)
                let (text, textRect, attributes) = layOutText(
                    translation.uppercased(with: locale),
                    in: area,
                    style: FontStyle(name: "ComicNeue-Bold"),
                    fontSizes: fontSize...fontSize,
                    locale: locale,
                    color: .black
                )
                texts.append(.init(text: text as NSString, rect: textRect, attributes: attributes, outline: .white))
                continue
            }
            // skip text that didn't change (names), also if just its punctuation did
            func letters(_ text: String) -> String {
                text.lowercased().filter(\.isLetter)
            }
            guard letters(translation) != letters(sourceTexts[index]) else { continue }

            // a tall line of OCR noise in the block doesn't widen the area much
            let padding = min(block.lineHeight, 2 * medianLineHeight) * PageTranslationLayout.erasePadding
            let area = block.rect.insetBy(dx: -padding, dy: -padding).intersection(bounds).integral
            guard !area.isEmpty else { continue }

            // the median color of the area's border is the background, leaving out edges of the page that cut the lettering
            let cutEdges = (top: block.rect.minY < 0, bottom: block.rect.maxY > bounds.maxY)
            // top, bottom, left, right
            var sides: [[PageTranslationLayout.RGB]] = [[], [], [], []]
            for x in stride(from: Int(area.minX), to: Int(area.maxX), by: 2) {
                if !cutEdges.top {
                    sides[0].append(bitmap.color(x, Int(area.minY)))
                }
                if !cutEdges.bottom {
                    sides[1].append(bitmap.color(x, Int(area.maxY) - 1))
                }
            }
            for y in stride(from: Int(area.minY), to: Int(area.maxY), by: 2) {
                sides[2].append(bitmap.color(Int(area.minX), y))
                sides[3].append(bitmap.color(Int(area.maxX) - 1, y))
            }
            func median(_ colors: [PageTranslationLayout.RGB]) -> PageTranslationLayout.RGB {
                (
                    PageTranslationLayout.median(colors.map { $0.0 }),
                    PageTranslationLayout.median(colors.map { $0.1 }),
                    PageTranslationLayout.median(colors.map { $0.2 })
                )
            }
            let samples = sides.flatMap { $0 }
            let background = median(samples)
            let isBackground = { (color: PageTranslationLayout.RGB) -> Bool in
                PageTranslationLayout.isSimilar(color, background)
            }
            // a shaded bubble or box: a side of the border is one color, but not the background's, so it isn't erased with one color
            let isShaded = sides.contains { side in
                let color = median(side)
                return !side.isEmpty && !isBackground(color)
                    && side.filter { PageTranslationLayout.isSimilar($0, color) }.count * 10 >= side.count * 7
            }
            // also text on a flat color whose area runs into artwork, e.g. in a tight bubble at the edge of a panel
            let letteringRect = block.rect.intersection(bounds).integral
            var textSamples = 0
            var textBackground = 0
            for y in stride(from: Int(letteringRect.minY), to: Int(letteringRect.maxY), by: 2) {
                for x in stride(from: Int(letteringRect.minX), to: Int(letteringRect.maxX), by: 2) {
                    textSamples += 1
                    textBackground += isBackground(bitmap.color(x, y)) ? 1 : 0
                }
            }
            let borderBackground = samples.filter(isBackground).count
            let isPlainBackground = !isShaded && (borderBackground * 10 >= samples.count * 7
                || (borderBackground * 2 >= samples.count && textBackground * 10 >= textSamples * 4))
            // e.g. paper texture, where text needs no outline
            let isTexture = samples.filter {
                PageTranslationLayout.isSimilar($0, background, tolerance: 2 * PageTranslationLayout.colorTolerance)
            }.count * 10 >= samples.count * 9
            // on artwork around it, text on a flat color is still erased like that if it's in a closed bubble (e.g. round or shaded)
            let plainErasure = isPlainBackground || !isShaded && textBackground * 10 >= textSamples * 4
                ? erasePlain(bitmap, block: block, area: area, background: background, requiresBubble: !isPlainBackground)
                : nil
            let erasure = plainErasure ?? eraseArtwork(bitmap, block: block, area: area, cutEdges: cutEdges, background: background)
            // the text was translated together with another block, or is translated on the neighboring page
            guard !translation.isEmpty, isTranslatedHere else { continue }

            // keep the text near where it was, with some room for longer translations
            let textArea = translationAreas[index]
            let pageTextArea = textArea.intersection(bounds)
            var layoutArea = textArea.insetBy(dx: -padding, dy: -padding).intersection(bounds).integral
            // also a bubble area a bit smaller than the text, which then runs into the bubble's rounded edges
            if let bubbleArea = erasure.bubbleArea?.intersection(
                textArea.insetBy(dx: -2 * block.lineHeight, dy: -block.lineHeight)
            ), bubbleArea.width * bubbleArea.height >= 0.7 * pageTextArea.width * pageTextArea.height {
                layoutArea = bubbleArea
            }

            let isLarge = block.lineHeight >= 1.4 * medianLineHeight
            // heavy lettering the model takes for shouting isn't a shout without an exclamation mark or large letters
            let isExclaimed = block.text.contains("!")
            let kind: LetteringKind = if erasure.isBox {
                .narration
            } else if
                (marks.contains(.shout) && isExclaimed)
                    || (marks.contains(.shout) || isExclaimed) && (isLarge || isPlainBackground && erasure.bubbleArea == nil)
            {
                .shout
            } else {
                .dialogue
            }
            let color = PageTranslationLayout.textColor(inkColor: erasure.inkColor, background: background)
            let bottomColor = erasure.bottomInkColor.map { PageTranslationLayout.textColor(inkColor: $0, background: background) }
            let translatedText = block.isAllCaps ? translation.uppercased(with: locale) : translation
            let match = matchFont(block: block, erasure: erasure, kind: kind, marks: marks, text: translatedText)
            let (text, laidOutRect, attributes) = layOutText(
                translatedText,
                in: layoutArea,
                style: match.style,
                fontSizes: min(PageTranslationLayout.minimumFontSize(imageWidth: bounds.width), match.fontSize)...match.fontSize,
                locale: locale,
                color: UIColor(red: CGFloat(color.0) / 255, green: CGFloat(color.1) / 255, blue: CGFloat(color.2) / 255, alpha: 1)
            )
            // on the page, also for lettering cut by its edge
            let textRect = CGRect(
                x: min(max(laidOutRect.minX, 0), max(0, bounds.maxX - laidOutRect.width)),
                y: min(max(laidOutRect.minY, 0), max(0, bounds.maxY - laidOutRect.height)),
                width: laidOutRect.width,
                height: laidOutRect.height
            )
            // on artwork, an outline keeps the text readable where it covers more than the erased area
            let outline = PageTranslationLayout.textColor(inkColor: nil, background: color)
            texts.append(.init(
                text: text as NSString,
                rect: textRect,
                attributes: attributes,
                outline: plainErasure != nil || isTexture ? nil : UIColor(
                    red: CGFloat(outline.0) / 255,
                    green: CGFloat(outline.1) / 255,
                    blue: CGFloat(outline.2) / 255,
                    alpha: 1
                ),
                bottomColor: bottomColor.map { UIColor(red: CGFloat($0.0) / 255, green: CGFloat($0.1) / 255, blue: CGFloat($0.2) / 255, alpha: 1) }
            ))
        }

        guard let erased = context.makeImage() else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        // like the original page, so the edges of pages next to each other don't show a seam when scaled
        format.opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
        let output = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            UIImage(cgImage: erased).draw(in: bounds)
            for text in texts {
                draw(text, in: renderer.cgContext)
            }
        }
        return output.cgImage
    }

    /// Draws a translation, with its outline, and shaded like the original lettering if it was.
    private nonisolated static func draw(_ text: DrawnText, in context: CGContext) {
        if let outline = text.outline, let font = text.attributes[.font] as? UIFont {
            var attributes = text.attributes
            attributes[.foregroundColor] = outline
            let radius = max(1, font.pointSize * 0.1)
            for step in 0..<12 {
                let angle = Double(step) * .pi / 6
                let rect = text.rect.offsetBy(dx: radius * cos(angle), dy: radius * sin(angle))
                text.text.draw(with: rect, options: .usesLineFragmentOrigin, attributes: attributes, context: nil)
            }
        }
        guard
            let bottomColor = text.bottomColor,
            let topColor = text.attributes[.foregroundColor] as? UIColor,
            let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
                locations: nil
            )
        else {
            text.text.draw(with: text.rect, options: .usesLineFragmentOrigin, attributes: text.attributes, context: nil)
            return
        }
        // shaded like the original lettering: the text is drawn, then filled with the gradient where it's drawn
        context.saveGState()
        context.clip(to: text.rect.insetBy(dx: -0.5 * text.rect.height, dy: -0.2 * text.rect.height))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        text.text.draw(with: text.rect, options: .usesLineFragmentOrigin, attributes: text.attributes, context: nil)
        context.setBlendMode(.sourceIn)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: text.rect.midX, y: text.rect.minY),
            end: CGPoint(x: text.rect.midX, y: text.rect.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// The color of the lettering, or the colors of its top and bottom if it's shaded from one color to another.
    private nonisolated static func inkColors(
        _ ink: [Bool],
        block: PageTranslationLayout.Block,
        window: CGRect,
        background: PageTranslationLayout.RGB,
        color: (Int) -> PageTranslationLayout.RGB
    ) -> (top: PageTranslationLayout.RGB?, bottom: PageTranslationLayout.RGB?) {
        let width = Int(window.width)
        let indices = ink.indices.filter { ink[$0] }
        let textRect = block.rect.offsetBy(dx: -window.minX, dy: -window.minY)
        func inkColor(where isIncluded: (CGFloat) -> Bool) -> PageTranslationLayout.RGB? {
            PageTranslationLayout.inkColor(indices.filter { isIncluded(CGFloat($0 / width)) }.map(color), background: background)
        }
        let all = inkColor { _ in true }
        // the lines of a bubble shaded together, e.g. from black to red
        guard
            block.lines.count >= 2,
            let top = inkColor(where: { $0 < textRect.minY + textRect.height / 3 }),
            let bottom = inkColor(where: { $0 >= textRect.maxY - textRect.height / 3 }),
            !PageTranslationLayout.isSimilar(top, bottom)
        else { return (all, nil) }
        return (top, bottom)
    }

    /// The recognized lines of a block, padded slightly, as a mask of the window.
    private nonisolated static func linesMask(_ block: PageTranslationLayout.Block, window: CGRect) -> [Bool] {
        let padding = 0.15 * block.lineHeight
        let lines = block.lines.map { $0.rect.insetBy(dx: -padding, dy: -padding).offsetBy(dx: -window.minX, dy: -window.minY) }
        let width = Int(window.width)
        return (0..<width * Int(window.height)).map { index in
            lines.contains { $0.contains(CGPoint(x: index % width, y: index / width)) }
        }
    }

    /// Erases lettering on a plain background: the ink connected to the text, filled in from the background around it.
    /// Also finds the speech bubble around the text, to fit the translation into its shape.
    private nonisolated static func erasePlain(
        _ bitmap: Bitmap,
        block: PageTranslationLayout.Block,
        area: CGRect,
        background: PageTranslationLayout.RGB,
        requiresBubble: Bool
    ) -> Erasure? {
        let bounds = CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
        let margin = max(3 * block.lineHeight, 0.6 * max(area.width, area.height))
        let window = area.insetBy(dx: -margin, dy: -margin).intersection(bounds).integral
        let width = Int(window.width)
        let height = Int(window.height)
        func color(_ index: Int) -> PageTranslationLayout.RGB {
            bitmap.color(Int(window.minX) + index % width, Int(window.minY) + index / width)
        }
        func isBackground(_ index: Int) -> Bool {
            PageTranslationLayout.isSimilar(color(index), background)
        }
        let textRect = block.rect.offsetBy(dx: -window.minX, dy: -window.minY)
        let bubble = PageTranslationLayout.bubbleMask(
            width: width,
            height: height,
            textRect: textRect,
            openEdges: .init(
                top: window.minY > 0,
                left: window.minX > 0,
                bottom: window.maxY < bounds.maxY,
                right: window.maxX < bounds.maxX
            ),
            // gaps up to about as wide as the strokes of the lettering, which scale with the page like the outline's flaws
            gapRadius: max(1, Int((block.lineHeight * 0.05).rounded())),
            isBackground: isBackground
        )
        guard bubble != nil || !requiresBubble else { return nil }
        // without a bubble outline around it, the lettering is taken to end a bit outside the padded text area
        let nearText = area
            .insetBy(dx: -0.5 * block.lineHeight, dy: -0.5 * block.lineHeight)
            .offsetBy(dx: -window.minX, dy: -window.minY)
        var region = bubble ?? (0..<width * height).map { nearText.contains(CGPoint(x: $0 % width, y: $0 / width)) }
        // whole glyphs, also where they reach outside the recognized text rect, and in a bubble a line just above or below
        // or punctuation beside it (e.g. "!?" or "...") that OCR missed, so it isn't left under the translation
        // (blocks side by side this close have overlapping erase areas, so they were merged into one)
        let seedRect = bubble == nil ? textRect : textRect.insetBy(dx: -0.5 * block.lineHeight, dy: -block.lineHeight)
        var ink = PageTranslationLayout.connectedInk(width: width, height: height, seedRect: seedRect, bound: region) {
            !isBackground($0)
        }
        // ink reaching the edge of that area is artwork or an outline the lettering touches, so then only the lines are erased
        let inside = nearText.insetBy(dx: 1.5, dy: 1.5)
        if bubble == nil, ink.indices.contains(where: { ink[$0] && !inside.contains(CGPoint(x: $0 % width, y: $0 / width)) }) {
            region = linesMask(block, window: window)
            ink = PageTranslationLayout.connectedInk(width: width, height: height, seedRect: textRect, bound: region) {
                !isBackground($0)
            }
        }
        let lettering = Self.inkColors(ink, block: block, window: window, background: background, color: color)
        PageTranslationLayout.eraseLettering(
            ink: ink,
            size: (width, height),
            seedRect: seedRect,
            region: region,
            radius: max(1, Int((block.lineHeight * 0.08).rounded())),
            isInk: { !isBackground($0) },
            isFaint: { !PageTranslationLayout.isSimilar(color($0), background, tolerance: PageTranslationLayout.colorTolerance / 3) },
            erase: { mask in
                PageTranslationLayout.inpaint(
                    width: width,
                    height: height,
                    mask: mask,
                    fallback: background,
                    canSample: isBackground,
                    color: color,
                    setColor: { bitmap.setColor(Int(window.minX) + $0 % width, Int(window.minY) + $0 / width, $1) }
                )
            }
        )

        let bubbleArea = bubble.flatMap { bubble in
            PageTranslationLayout.inscribedRect(
                in: bubble,
                width: width,
                height: height,
                around: CGPoint(x: textRect.midX, y: textRect.midY)
            )
        }.map { rect in
            let inset = block.lineHeight * 0.25
            return rect.offsetBy(dx: window.minX, dy: window.minY).insetBy(dx: inset, dy: inset)
        }
        // a narration box fills its bounding rect
        let isBox = bubble.map { bubble in
            var minX = width, minY = height, maxX = 0, maxY = 0, count = 0
            for index in bubble.indices where bubble[index] {
                minX = min(minX, index % width)
                maxX = max(maxX, index % width)
                minY = min(minY, index / width)
                maxY = max(maxY, index / width)
                count += 1
            }
            return count * 10 >= (maxX - minX + 1) * (maxY - minY + 1) * 9
        } ?? false
        return Erasure(
            window: window,
            ink: ink,
            inkColor: lettering.top,
            bottomInkColor: lettering.bottom,
            bubbleArea: bubbleArea,
            isBox: isBox
        )
    }

    /// Erases lettering on a gradient or artwork: the background is estimated from the area's border,
    /// and only what differs from it is erased. Where the background isn't smooth enough for that,
    /// the whole area is covered with the estimate.
    private nonisolated static func eraseArtwork(
        _ bitmap: Bitmap,
        block: PageTranslationLayout.Block,
        area: CGRect,
        cutEdges: (top: Bool, bottom: Bool),
        background: PageTranslationLayout.RGB
    ) -> Erasure {
        let bounds = CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
        let window = area.insetBy(dx: -0.3 * block.lineHeight, dy: -0.3 * block.lineHeight).intersection(bounds).integral
        let width = Int(window.width)
        let height = Int(window.height)
        func color(_ index: Int) -> PageTranslationLayout.RGB {
            bitmap.color(Int(window.minX) + index % width, Int(window.minY) + index / width)
        }
        func setColor(_ index: Int, _ newColor: PageTranslationLayout.RGB) {
            bitmap.setColor(Int(window.minX) + index % width, Int(window.minY) + index / width, newColor)
        }
        // the edges of the page that cut the lettering are estimated too
        let interior = (0..<width * height).map { index in
            let x = index % width
            let y = index / width
            let isCutRow = (y == 0 && cutEdges.top) || (y == height - 1 && cutEdges.bottom)
            return isCutRow || x > 0 && y > 0 && x < width - 1 && y < height - 1
        }
        // on paper texture or a similar fine background, lettering and art crossing the border aren't sampled
        func isSimilarToBackground(_ index: Int) -> Bool {
            PageTranslationLayout.isSimilar(color(index), background, tolerance: 2 * PageTranslationLayout.colorTolerance)
        }
        let border = interior.indices.filter { !interior[$0] }
        let isFine = border.filter(isSimilarToBackground).count * 10 >= border.count * 9
        let estimate = PageTranslationLayout.borderInterpolation(
            width: width,
            height: height,
            interior: interior,
            canSample: isFine ? isSimilarToBackground : { _ in true },
            color: color
        )
        // inside, compared with the estimate, so a shaded background is sampled across its shades
        let canSample: (Int) -> Bool = isFine
            ? { PageTranslationLayout.isSimilar(color($0), estimate[$0], tolerance: 2 * PageTranslationLayout.colorTolerance) }
            : { _ in true }
        let textRect = block.rect.offsetBy(dx: -window.minX, dy: -window.minY)
        let ink = PageTranslationLayout.connectedInk(width: width, height: height, seedRect: textRect, bound: interior) {
            !PageTranslationLayout.isSimilar(color($0), estimate[$0])
        }
        let inkCount = ink.reduce(0) { $1 ? $0 + 1 : $0 }
        // lettering covers far less than its rect; more "ink" than that means the background has detail of its own
        guard inkCount * 2 < Int(textRect.width * textRect.height) else {
            // then only the recognized lines are covered, filled in from around them
            let lines = linesMask(block, window: window)
            let mask = interior.indices.map { interior[$0] && lines[$0] }
            PageTranslationLayout.inpaint(
                width: width,
                height: height,
                mask: mask,
                fallback: background,
                canSample: canSample,
                color: color,
                setColor: setColor
            )
            return Erasure(window: window, ink: ink, inkColor: nil)
        }
        let lettering = Self.inkColors(ink, block: block, window: window, background: background, color: color)
        PageTranslationLayout.eraseLettering(
            ink: ink,
            size: (width, height),
            seedRect: textRect,
            region: interior,
            radius: max(1, Int((block.lineHeight * 0.08).rounded())),
            isInk: { !PageTranslationLayout.isSimilar(color($0), estimate[$0]) },
            isFaint: { !PageTranslationLayout.isSimilar(color($0), estimate[$0], tolerance: PageTranslationLayout.colorTolerance / 3) },
            erase: { mask in
                PageTranslationLayout.inpaint(
                    width: width,
                    height: height,
                    mask: mask,
                    fallback: background,
                    canSample: canSample,
                    color: color,
                    setColor: setColor
                )
            }
        )
        return Erasure(window: window, ink: ink, inkColor: lettering.top, bottomInkColor: lettering.bottom)
    }

    /// Picks the font for a kind of lettering: Comic Neue for dialogue, Bangers for shouts, and for narration
    /// (and scripts the comic fonts don't have) the system font variant whose rendering of the longest line looks most like the original lettering
    /// (first the width, by the length of the line, then the weight, by the thickness of the strokes).
    /// Italics are used if the original leans right. The font size is the one at which the letters are as tall as the original ones.
    private nonisolated static func matchFont(
        block: PageTranslationLayout.Block,
        erasure: Erasure,
        kind: LetteringKind,
        marks: PageTranslationLayout.LetteringMarks,
        text: String
    ) -> (style: FontStyle, fontSize: CGFloat) {
        var style = switch kind {
            case .dialogue: FontStyle(name: "ComicNeue-Bold")
            case .shout: FontStyle(name: "Bangers-Regular")
            case .narration: FontStyle()
        }
        // the comic fonts only have latin letters
        if let name = style.name, let font = UIFont(name: name, size: 12) {
            let characters = CTFontCopyCharacterSet(font) as CharacterSet
            if !text.unicodeScalars.allSatisfy({ characters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }) {
                style = FontStyle()
            }
        }
        /// Heavy or slanted lettering as the cloud model marks it, where it's too small to measure:
        /// the model also marks lettering that only looks heavier than in other bubbles, so measurements come first.
        func marked(_ style: FontStyle, italic: Bool = true) -> FontStyle {
            var style = style
            if italic && marks.contains(.italic) {
                style.italicize(slant: 0.2)
            }
            guard marks.contains(.bold) else { return style }
            if style.name == nil {
                style.weight = style.weight.rawValue < UIFont.Weight.heavy.rawValue ? .heavy : style.weight
            } else if style.name != "Bangers-Regular" { // already heavy, more closes its letters
                style.extraWeight = max(style.extraWeight, 3)
            }
            return style
        }
        let fallback = (marked(style), block.lineHeight * 1.05)
        let window = erasure.window
        guard
            let line = block.lines.max(by: { $0.text.count < $1.text.count }),
            let original = PageTranslationLayout.inkMetrics(
                erasure.ink,
                width: Int(window.width),
                height: Int(window.height),
                in: line.rect
                    .insetBy(dx: -0.1 * line.rect.height, dy: -0.1 * line.rect.height)
                    .offsetBy(dx: -window.minX, dy: -window.minY)
            ),
            original.height >= 10,
            CGFloat(original.height) > 0.4 * line.rect.height,
            CGFloat(original.height) < 1.5 * line.rect.height
        else { return fallback }

        let lineRect = line.rect.offsetBy(dx: -window.minX, dy: -window.minY)
        let slant = PageTranslationLayout.slant(erasure.ink, width: Int(window.width), height: Int(window.height), in: lineRect)
        if slant >= 0.1 {
            style.italicize(slant: slant)
        }

        let renderSize = min(96, max(24, CGFloat(original.height) * 1.4))
        func measure(_ style: FontStyle) -> PageTranslationLayout.InkMetrics? {
            let attributed = NSAttributedString(string: line.text, attributes: [
                .font: style.font(ofSize: renderSize),
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            let bounds = CTLineGetBoundsWithOptions(ctLine, .useGlyphPathBounds)
            let width = Int(bounds.width.rounded(.up)) + 4
            let height = Int(bounds.height.rounded(.up)) + 4
            guard
                width > 4, height > 4, width * height < 4_000_000,
                let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ),
                let data = context.data
            else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(gray: 0, alpha: 1)
            context.textPosition = CGPoint(x: 2 - bounds.minX, y: 2 - bounds.minY)
            CTLineDraw(ctLine, context)
            let pixels = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height)
            let bytesPerRow = context.bytesPerRow
            // the same threshold as for the page, which counts anti-aliased edges as ink
            let mask = (0..<width * height).map { index in
                Int(pixels[index / width * bytesPerRow + index % width]) < 255 - PageTranslationLayout.colorTolerance
            }
            return PageTranslationLayout.inkMetrics(mask, width: width, height: height)
        }
        func lengthDifference(_ metrics: PageTranslationLayout.InkMetrics) -> Double {
            abs(log(Double(metrics.width) * Double(original.height) / Double(metrics.height) / Double(original.width)))
        }

        func strokeDifference(_ metrics: PageTranslationLayout.InkMetrics) -> Double {
            abs(log(metrics.strokeRatio / original.strokeRatio))
        }

        var best = measure(style).map { (style: style, metrics: $0) }
        // the bundled fonts come in one width and weight
        for width in [UIFont.Width.compressed, .condensed, .expanded] where style.name == nil {
            var candidate = style
            candidate.width = width
            if let metrics = measure(candidate), best.map({ lengthDifference(metrics) < lengthDifference($0.metrics) }) ?? true {
                best = (candidate, metrics)
            }
        }
        // strokes of small lettering are only a few pixels thick, too few to tell weights apart
        if let widthMatch = best, style.name == nil, original.height >= 16 {
            for weight in [UIFont.Weight.regular, .medium, .semibold, .heavy, .black] {
                var candidate = widthMatch.style
                candidate.weight = weight
                if let metrics = measure(candidate), let current = best, strokeDifference(metrics) < strokeDifference(current.metrics) {
                    best = (candidate, metrics)
                }
            }
        }
        guard var best else { return fallback }
        // the bundled fonts are thickened to heavier lettering, by the difference in stroke width at the size they're drawn
        if style.name != nil, original.height >= 16, original.strokeRatio > 1.15 * best.metrics.strokeRatio {
            let difference = original.strokeRatio - best.metrics.strokeRatio
            best.style.extraWeight = min(4, 100 * CGFloat(difference) * CGFloat(best.metrics.height) / renderSize)
        }
        // strokes of small lettering are too thin to measure their weight
        let matched = original.height >= 16 ? best.style : marked(best.style, italic: false)
        return (matched, renderSize * CGFloat(original.height) / CGFloat(best.metrics.height))
    }

    /// Lays out text in the area at about the size of the original lettering, with lines of about equal length.
    /// Words too long for the area are hyphenated. If the text doesn't fit at the minimum size, it overflows the area slightly.
    private nonisolated static func layOutText(
        _ text: String,
        in area: CGRect,
        style: FontStyle,
        fontSizes: ClosedRange<CGFloat>,
        locale: Locale,
        color: UIColor
    ) -> (text: String, rect: CGRect, attributes: [NSAttributedString.Key: Any]) {
        var text = text
        var hyphenates = false
        func textAttributes(_ fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center
            paragraphStyle.lineBreakMode = .byWordWrapping
            paragraphStyle.hyphenationFactor = hyphenates ? 1 : 0
            return [
                .font: style.font(ofSize: fontSize),
                .foregroundColor: color,
                .paragraphStyle: paragraphStyle,
                .obliqueness: style.obliqueness,
                // negative: filled and outlined
                .strokeWidth: -style.extraWeight,
                // the outline widens each letter, so they're spaced by as much to stay apart
                .kern: style.extraWeight / 100 * fontSize
            ]
        }
        func textHeight(_ attributes: [NSAttributedString.Key: Any], width: CGFloat) -> CGFloat {
            ceil((text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: .usesLineFragmentOrigin,
                attributes: attributes,
                context: nil
            ).height)
        }
        func widestWord(_ attributes: [NSAttributedString.Key: Any]) -> CGFloat {
            // a hyphenated word only needs room for its longest piece and a hyphen
            let pieces = text.split(whereSeparator: \.isWhitespace).flatMap { word in
                let parts = word.split(separator: "\u{AD}")
                return parts.count > 1 ? parts.map { String($0) + "-" } : [String(word)]
            }
            return ceil(pieces.map { ($0 as NSString).size(withAttributes: attributes).width }.max() ?? 0)
        }
        func fittingFontSize() -> CGFloat {
            PageTranslationLayout.fittingFontSize(
                maximum: fontSizes.upperBound,
                minimum: fontSizes.lowerBound,
                size: area.size
            ) { fontSize in
                let attributes = textAttributes(fontSize)
                return (textHeight(attributes, width: area.width), widestWord(attributes))
            }
        }

        var fontSize = fittingFontSize()
        if widestWord(textAttributes(fontSize)) > area.width {
            let attributes = textAttributes(fontSize)
            text = text.split(separator: " ", omittingEmptySubsequences: false).map { word in
                let word = String(word)
                return (word as NSString).size(withAttributes: attributes).width > area.width ? hyphenated(word, locale: locale) : word
            }.joined(separator: " ")
            hyphenates = true
            fontSize = fittingFontSize()
        }
        let attributes = textAttributes(fontSize)
        let wordWidth = widestWord(attributes)
        let width = PageTranslationLayout.balancedWidth(minimum: wordWidth, maximum: max(area.width, wordWidth)) {
            textHeight(attributes, width: $0)
        }
        let height = textHeight(attributes, width: width)
        let rect = CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
        return (text, rect, attributes)
    }

    /// Inserts soft hyphens at the hyphenation points of a word, where text layout may break it.
    private nonisolated static func hyphenated(_ word: String, locale: Locale) -> String {
        let locale = locale as CFLocale
        guard CFStringIsHyphenationAvailableForLocale(locale) else { return word }
        // the hyphenation dictionary works on lowercase words; uppercase letters like "ß" can change the length
        let lowercased = word.lowercased()
        let string = (lowercased.utf16.count == word.utf16.count ? lowercased : word) as NSString
        var breaks: [Int] = []
        var index = string.length
        while index > 0 {
            let location = CFStringGetHyphenationLocationBeforeIndex(
                string as CFString,
                index,
                CFRange(location: 0, length: string.length),
                0,
                locale,
                nil
            )
            guard location != kCFNotFound, location > 0, location < index else { break }
            breaks.append(location)
            index = location
        }
        // from the end, so earlier locations stay valid
        let result = NSMutableString(string: word)
        for location in breaks {
            result.insert("\u{AD}", at: location)
        }
        return result as String
    }
}

/// Provides a translation session to `PageTranslator` while the reader is shown.
@available(iOS 18.0, *)
struct PageTranslationSessionView: View {
    let source: Locale.Language
    let target: Locale.Language

    var body: some View {
        Color.clear
            .translationTask(source: source, target: target) { session in
                await PageTranslator.shared.serve(session)
            }
            .onDisappear {
                PageTranslator.shared.stopTranslatingAhead()
            }
    }
}
