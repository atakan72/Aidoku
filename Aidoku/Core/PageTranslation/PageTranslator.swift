//
//  PageTranslator.swift
//  Aidoku
//
//  Created by atakan72 on 12/10/26.
//

import AidokuRunner
import FoundationModels
import Nuke
import Translation
import UIKit

/// Translates the text of comic pages: Vision OCR → group lines into bubbles
/// → Claude with an API key, otherwise Apple Intelligence (iOS 26+) or the Translation framework → erase and typeset.
@available(iOS 18.0, *)
@MainActor
@Observable
final class PageTranslator {
    static let shared = PageTranslator()

    /// How many pages of the chapter are translated ahead, while it's in progress.
    private(set) var progress: (done: Int, total: Int)?

    /// The language of the current chapter, and the language to translate into.
    private(set) var source = Locale.Language(identifier: "en")
    private(set) var target = PageTranslator.targetLanguage()
    /// The API key the cloud model refused, so pages are translated on this device until it's changed.
    var invalidApiKey: String?

    /// Whether speech bubbles side by side are read from right to left (manga).
    @ObservationIgnored private var isRightToLeft = false
    /// Whether the pages are shown one below the other without gaps (webtoons), so lettering can be cut by the edge between two pages.
    @ObservationIgnored private var isContinuous = false
    /// The manga being read, to store its translations and glossary.
    @ObservationIgnored private(set) var manga: MangaIdentifier?
    /// The pages of the chapters in the reader by chapter, and how to load them, for the neighbors of pages in a continuous reader.
    @ObservationIgnored private var chapterPages: [String: [Page]] = [:]
    @ObservationIgnored private var chapterSource: AidokuRunner.Source?
    @ObservationIgnored private var chapterPageStore: ReaderTemporaryPageStore?
    private struct Glossary {
        var manga: MangaIdentifier
        var language: String
        var entries: [String]
    }

    /// The glossary used last, so it isn't read for every page.
    @ObservationIgnored private var lastGlossary: Glossary?

    let cache = NSCache<NSString, UIImage>()

    // pages are translated one at a time, newest request first, so fast page flips don't pile up work
    @ObservationIgnored private var isTranslating = false
    @ObservationIgnored private var waitingPages: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var aheadTask: Task<Void, Never>?
    // pages whose lettering is already in the language to translate into, so they aren't recognized again
    @ObservationIgnored private var untranslatedPages: Set<String> = []

    @ObservationIgnored var batchTask: Task<Void, Never>?
    @ObservationIgnored var submissionTask: Task<Void, Never>?
    @ObservationIgnored var downloadTask: Task<Void, Never>?
    /// The chapter numbers of the downloads translated since launch.
    @ObservationIgnored var translatedDownloads: Set<String> = []
    /// Pages of the current manga waiting for a batch ("chapter|page").
    @ObservationIgnored var batchPages: Set<String> = []
    /// Chapters being sent as batches, and those of them being read meanwhile, which aren't sent then.
    @ObservationIgnored var submittingChapters: Set<String> = []
    @ObservationIgnored var readChapters: Set<String> = []
    @ObservationIgnored var settlingChapters: [String: Task<Void, Never>] = [:]
    /// Batches stopped because their chapter was opened, and batches whose translations are being stored.
    @ObservationIgnored var settledBatches: Set<String> = []
    @ObservationIgnored var finishingBatches: Set<String> = []

    private struct Request {
        let id: Int
        let texts: [String]
    }

    // translation requests are handed to the session provided by `PageTranslationSessionView`
    @ObservationIgnored private var requests: AsyncStream<Request>.Continuation?
    @ObservationIgnored private var pendingRequests: [Int: CheckedContinuation<[String]?, Never>] = [:]
    @ObservationIgnored private var nextRequestId = 0
    @ObservationIgnored private var sessionId = 0
    @ObservationIgnored private var hasPromptedDownload = false
    @ObservationIgnored private var hasLoggedModelAvailability = false
    @ObservationIgnored var hasLoggedLimit = false

    // recently translated lines, given to the language model so it knows the story so far
    @ObservationIgnored var recentTranslations: [(source: String, target: String)] = []

    /// What pages are translated with, taken when a page's translation starts,
    /// so it isn't translated or stored for another chapter or language that was configured meanwhile.
    struct Context: Equatable {
        var manga: MangaIdentifier?
        var source: Locale.Language
        var target: Locale.Language
        var isRightToLeft: Bool
        var isContinuous: Bool

        var sourceCode: String { source.languageCode?.identifier ?? "en" }
        var targetCode: String { target.languageCode?.identifier ?? "en" }
    }

    var context: Context {
        Context(manga: manga, source: source, target: target, isRightToLeft: isRightToLeft, isContinuous: isContinuous)
    }

    init() {
        cache.totalCostLimit = 40 * 1024 * 1024
        Task.detached(priority: .background) {
            await PageTranslationStore.shared.removeExpired()
        }
        checkBatches()
    }

    /// Sets the manga, language and reading mode of the chapter being read. Chapters without a language are taken as English.
    func configure(manga: MangaIdentifier, language: String?, readingMode: ReadingMode) {
        let source = Self.language(language)
        let target = Self.targetLanguage()
        let isRightToLeft = readingMode == .rtl
        let isContinuous = readingMode == .webtoon || readingMode == .continuous
        if source != self.source || target != self.target || isRightToLeft != self.isRightToLeft || isContinuous != self.isContinuous {
            cache.removeAllObjects()
            untranslatedPages.removeAll()
        }
        if manga != self.manga {
            chapterPages.removeAll()
        }
        self.manga = manga
        self.source = source
        self.target = target
        self.isRightToLeft = isRightToLeft
        self.isContinuous = isContinuous
    }

    /// Removes all stored translations, also those shown already.
    func removeAllTranslations() async {
        cache.removeAllObjects()
        untranslatedPages.removeAll()
        lastGlossary = nil
        batchPages.removeAll()
        await PageTranslationStore.shared.removeAll()
    }

    /// The language chosen to translate into, or else the app's language.
    private nonisolated static func targetLanguage() -> Locale.Language {
        let code = AppSettings.reader.translationLanguage.get()
        return Locale.Language(identifier: code.isEmpty ? Bundle.main.preferredLocalizations.first ?? "en" : code)
    }

    static func language(_ code: String?) -> Locale.Language {
        Locale.Language(identifier: code.flatMap { $0 == "multi" ? nil : $0 } ?? "en")
    }

    /// Cache key for a displayed page image. Page indices aren't reliable (often 0), so use the image source.
    static func cacheKey(page: Page, image: UIImage, language: Locale.Language) -> String {
        let source = page.imageURL
            ?? page.base64.map { String($0.hashValue) }
            ?? String(ObjectIdentifier(image).hashValue)
        // in pixels, like the recognized text, since processed images can have another scale at the same size
        let size = "\(image.size.width * image.scale)x\(image.size.height * image.scale)"
        return "\(language.minimalIdentifier)|\(page.chapterId)|\(page.zipURL ?? "")|\(source)|\(size)"
    }

    /// Key of a page's translation into a language in the stored translations of its chapter,
    /// by its image source, which stays the same across launches.
    static func storageKey(page: Page, language: Locale.Language) -> String? {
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
        translated?.pageTranslationOriginal = image
        return translated
    }

    private func translatedImage(_ image: UIImage, page: Page) async -> UIImage? {
        let context = context
        let key = Self.cacheKey(page: page, image: image, language: context.target)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        guard
            image.imageOrientation == .up,
            let cgImage = image.cgImage,
            context.sourceCode != context.targetCode,
            !untranslatedPages.contains(key)
        else { return nil }

        // a stored translation is only drawn, which doesn't wait for the pages being recognized and translated
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        var stored = await storedPage(page, imageSize: imageSize, context: context)
        let waits = stored == nil
        if waits {
            await waitForTurn()
        }
        defer {
            if waits {
                finishTurn()
            }
        }
        // the page may have been flipped past or translated by another request in the meantime
        guard !Task.isCancelled else { return nil }
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        if waits {
            stored = await storedPage(page, imageSize: imageSize, context: context)
        }

        // once started, finish the page even if it's scrolled away or shown again,
        // so the work isn't thrown away and the result is cached for when it's shown
        return await Task { [stored] in
            await self.translateUncached(image, key: key, page: page, stored: stored, context: context)
        }.value
    }

    /// The stored translation of a page at the given size, once the batch it's in has ended or is cancelled.
    private func storedPage(_ page: Page, imageSize: CGSize, context: Context) async -> PageTranslationLayout.StoredPage? {
        let chapter = page.chapterId
        guard let manga = context.manga, let storageKey = Self.storageKey(page: page, language: context.target) else { return nil }
        // pages of a batch that hasn't ended are translated right away instead
        if submittingChapters.contains(chapter) || batchPages.contains("\(chapter)|\(storageKey)") {
            await settleBatches(of: chapter, manga: manga)
        }
        // the same page may be shown at another size, e.g. when downloaded
        let stored = await PageTranslationStore.shared.page(manga: manga, chapter: chapter, key: storageKey)
        return stored?.blocks(imageSize: imageSize) != nil ? stored : nil
    }

    private func translateUncached(
        _ image: UIImage,
        key: String,
        page: Page,
        stored: PageTranslationLayout.StoredPage?,
        context: Context
    ) async -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        let chapter = page.chapterId
        let storageKey = Self.storageKey(page: page, language: context.target)

        let blocks: [PageTranslationLayout.Block]
        let texts: [String]
        let translations: [String]
        // a page recognized without its neighbors isn't stored or cached, so it's recognized again once they're known
        var isComplete = true
        if let stored, let storedBlocks = stored.blocks(imageSize: imageSize) {
            blocks = storedBlocks
            texts = stored.sourceTexts
            translations = stored.translations
        } else {
            var neighbors = PageNeighbors()
            if context.isContinuous {
                if let found = await self.neighbors(of: page) {
                    neighbors = found
                } else {
                    isComplete = false
                }
            }
            blocks = await Self.recognizeBlocks(
                in: cgImage,
                neighbors: neighbors,
                language: context.source,
                isRightToLeft: context.isRightToLeft
            )
            guard !blocks.isEmpty else { return nil }

            texts = blocks.map(\.sourceText)
            // chapters without a language (or of sources with several) are taken as English, but may be in the language to translate into
            guard !Self.isWritten(in: context.target, texts) else {
                untranslatedPages.insert(key)
                return nil
            }
            guard let result = await translateTexts(texts, image: cgImage, context: context) else { return nil }
            translations = result
            if isComplete, let manga = context.manga, let storageKey {
                let storedPage = PageTranslationLayout.StoredPage(
                    blocks: blocks,
                    sourceTexts: texts,
                    translations: translations,
                    imageSize: imageSize
                )
                await PageTranslationStore.shared.save(storedPage, key: storageKey, manga: manga, chapter: chapter)
            }
        }
        guard translations.count == blocks.count, texts.count == blocks.count else { return nil }

        let store = PageTranslationStore.shared
        var lettering = Lettering(locale: Locale(identifier: context.target.maximalIdentifier))
        var shownTranslations = translations
        if let manga = context.manga {
            lettering.dialogueWeight = PageTranslationLayout.usualDialogueWeight(await store.dialogueWeights(manga: manga))
            // also in pages translated before a word was replaced
            let replacedWords = await store.replacedWords(manga: manga, language: context.target.minimalIdentifier)
            shownTranslations = translations.map { PageTranslationLayout.replacingWords(in: $0, with: replacedWords) }
        }
        let rendered = await Task.detached(priority: .userInitiated) { [shownTranslations] in
            Self.render(cgImage, blocks: blocks, sourceTexts: texts, translations: shownTranslations, lettering: lettering)
        }.value
        guard let rendered else { return nil }
        if let manga = context.manga {
            await store.add(dialogueWeights: rendered.dialogueWeights, manga: manga)
        }
        let result = UIImage(cgImage: rendered.image, scale: image.scale, orientation: .up)

        // not cached if the reader shows another chapter or reading mode meanwhile
        if isComplete, context == self.context {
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
                // a stopped task doesn't show its progress anymore, it may have been replaced by one for another chapter
                guard !Task.isCancelled else { return }
                progress = (index, pages.count)
                guard let image = await Self.loadImage(of: page, source: source, pageStore: pageStore) else { continue }
                guard !Task.isCancelled else { return }
                // stored translations are drawn when shown, without waiting, so they don't push the shown pages out of the cache
                if
                    let cgImage = image.cgImage,
                    await storedPage(page, imageSize: CGSize(width: cgImage.width, height: cgImage.height), context: context) != nil
                {
                    continue
                }
                _ = await translate(image, page: page)
            }
            if !Task.isCancelled {
                progress = nil
            }
        }
    }

    func stopTranslatingAhead() {
        aheadTask?.cancel()
        aheadTask = nil
        submissionTask?.cancel()
        submissionTask = nil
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
        do {
            return try await ImagePipeline.shared.image(for: request)
        } catch {
            LogManager.logger.debug("Page translation: page image didn't load: \(error)")
            return nil
        }
    }

    /// Keeps the pages of a chapter shown in the reader, e.g. one added before or after the current one in a continuous reader.
    /// The images of the pages before and after a page of the chapters in the reader.
    func neighbors(of page: Page) async -> PageNeighbors? {
        await Self.neighbors(of: page, in: chapterPages[page.chapterId] ?? [], source: chapterSource, pageStore: chapterPageStore)
    }

    func register(_ pages: [Page]) {
        for (chapter, pages) in Dictionary(grouping: pages, by: \.chapterId) {
            chapterPages[chapter] = pages
        }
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

    /// The glossary of a manga for a language.
    func glossary(manga: MangaIdentifier, language: Locale.Language) async -> [String] {
        let language = language.minimalIdentifier
        if let lastGlossary, lastGlossary.manga == manga, lastGlossary.language == language {
            return lastGlossary.entries
        }
        let entries = await PageTranslationStore.shared.glossary(manga: manga, language: language)
        lastGlossary = Glossary(manga: manga, language: language, entries: entries)
        return entries
    }

    /// Adds the names and terms the cloud model listed to the glossary of a manga for a language.
    func addToGlossary(_ entries: [String], manga: MangaIdentifier, language: Locale.Language) async {
        guard !entries.isEmpty else { return }
        let merged = PageTranslationLayout.mergeGlossary(await glossary(manga: manga, language: language), with: entries)
        lastGlossary = Glossary(manga: manga, language: language.minimalIdentifier, entries: merged)
        await PageTranslationStore.shared.save(glossary: merged, manga: manga, language: language.minimalIdentifier)
    }
}

// MARK: - Translating Text

@available(iOS 18.0, *)
extension PageTranslator {
    /// Translates the texts of a page with the best available model.
    func translateTexts(_ texts: [String], image: CGImage, context: Context) async -> [String]? {
        if let result = await translateWithCloudModel(texts, image: image, context: context) {
            return result
        } else if #available(iOS 26.0, *), let result = await translateWithLanguageModel(texts, context: context) {
            return result
        } else {
            return await translateWithSession(texts, context: context)
        }
    }

    /// Fills in bubbles the model skipped with the translation session and remembers the page as context.
    /// Returns nil if the model translated none of the bubbles.
    func completed(_ parsed: [String?], texts: [String], output: String, context: Context) async -> [String]? {
        let missing = parsed.indices.filter { parsed[$0] == nil }
        guard missing.count < texts.count else {
            LogManager.logger.error("Page translation: unexpected language model output: \(output.prefix(200))")
            return nil
        }
        var translations = zip(parsed, texts).map { $0 ?? $1 }
        if
            !missing.isEmpty,
            let fallback = await translateWithSession(missing.map { texts[$0] }, context: context),
            fallback.count == missing.count
        {
            for (index, translation) in zip(missing, fallback) {
                translations[index] = translation
            }
        }
        recentTranslations = Array((recentTranslations + zip(texts, translations).map { (source: $0, target: $1) }).suffix(12))
        return translations
    }

    /// Translates a page's bubbles together with Apple Intelligence, which gives much more natural results
    /// than translating each bubble on its own. Bubbles the model skipped are translated with the translation session.
    /// Returns nil if the model isn't available or gave no usable output.
    @available(iOS 26.0, *)
    private func translateWithLanguageModel(_ texts: [String], context: Context) async -> [String]? {
        // comics often contain violence, so allow transforming sensitive text (only applies to plain text output)
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard model.isAvailable, model.supportedLanguages.contains(where: { $0.languageCode == context.target.languageCode }) else {
            if !hasLoggedModelAvailability {
                hasLoggedModelAvailability = true
                LogManager.logger.info("Page translation: Apple Intelligence unavailable (\(model.availability)), using Translate")
            }
            return nil
        }

        var replacedWords: [PageTranslationLayout.ReplacedWord] = []
        if let manga = context.manga {
            replacedWords = await PageTranslationStore.shared.replacedWords(manga: manga, language: context.target.minimalIdentifier)
        }
        let prompt = PageTranslationLayout.languageModelPrompt(texts: texts, context: recentTranslations, replacedWords: replacedWords)
        let instructions = PageTranslationLayout.languageModelInstructions(source: context.sourceCode, target: context.targetCode)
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

        return await completed(PageTranslationLayout.parseNumberedLines(output, count: texts.count), texts: texts, output: output, context: context)
    }

    /// Translates texts with the translation session, which is for the languages of the chapter being read.
    private func translateWithSession(_ texts: [String], context: Context) async -> [String]? {
        guard let requests, context.source == source, context.target == target else { return nil }
        nextRequestId += 1
        let id = nextRequestId
        return await withCheckedContinuation { continuation in
            pendingRequests[id] = continuation
            if case .terminated = requests.yield(Request(id: id, texts: texts)) {
                pendingRequests.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }
}

// MARK: - Translation Session

@available(iOS 18.0, *)
extension PageTranslator {
    /// Handles translation requests with the given session until the session's view disappears.
    func serve(_ session: TranslationSession) async {
        endSession()
        let sessionId = self.sessionId
        let availability = LanguageAvailability()
        let source = source
        let target = target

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
}

extension UIImage {
    // only its address is used, as the key of the associated object; it's never read or written
    nonisolated(unsafe) private static var pageTranslationOriginalKey: UInt8 = 0

    /// The original of a translated page image, attached to it for showing it again.
    var pageTranslationOriginal: UIImage? {
        get { objc_getAssociatedObject(self, &Self.pageTranslationOriginalKey) as? UIImage }
        set { objc_setAssociatedObject(self, &Self.pageTranslationOriginalKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}
