//
//  PageTranslationStore.swift
//  Aidoku
//
//  Created by atakan72 on 12/11/26.
//

import CryptoKit
import Foundation

/// Translated pages and the glossary of each manga, so pages aren't translated (and paid for) twice.
/// Kept until the manga is removed from the library; translations of manga not in the library expire after 30 days.
actor PageTranslationStore {
    static let shared = PageTranslationStore()

    private struct StoredManga: Codable {
        var id: MangaIdentifier
    }

    /// Pages of a chapter sent to Claude as a Message Batch, waiting for their translations.
    struct Batch: Codable {
        var id: String
        var manga: MangaIdentifier
        var chapter: String
        /// The language the pages are translated into.
        var language: String
        /// The recognized pages by their keys, without translations.
        var pages: [String: PageTranslationLayout.StoredPage]
    }

    private static let directory = FileManager.default.applicationSupportDirectory.appendingPathComponent("PageTranslations")
    private static let expiry: TimeInterval = 30 * 24 * 60 * 60

    func pages(manga: MangaIdentifier, chapter: String) -> [String: PageTranslationLayout.StoredPage] {
        read(chapterURL(manga: manga, chapter: chapter)) ?? [:]
    }

    func page(manga: MangaIdentifier, chapter: String, key: String) -> PageTranslationLayout.StoredPage? {
        pages(manga: manga, chapter: chapter)[key]
    }

    func save(_ page: PageTranslationLayout.StoredPage, key: String, manga: MangaIdentifier, chapter: String) {
        save([key: page], manga: manga, chapter: chapter)
    }

    func save(_ pages: [String: PageTranslationLayout.StoredPage], manga: MangaIdentifier, chapter: String) {
        createMangaFile(manga)
        let url = chapterURL(manga: manga, chapter: chapter)
        write((read(url) ?? [:]).merging(pages) { $1 }, to: url)
    }

    /// The names and terms of a manga and their translations into a language, so they're translated the same on every page.
    func glossary(manga: MangaIdentifier, language: String) -> [String] {
        read(glossaryURL(manga: manga, language: language)) ?? []
    }

    func save(glossary: [String], manga: MangaIdentifier, language: String) {
        createMangaFile(manga)
        write(glossary, to: glossaryURL(manga: manga, language: language))
    }

    /// The words replaced in all translations of a manga into a language.
    func replacedWords(manga: MangaIdentifier, language: String) -> [PageTranslationLayout.ReplacedWord] {
        read(replacedWordsURL(manga: manga, language: language)) ?? []
    }

    func save(replacedWords: [PageTranslationLayout.ReplacedWord], manga: MangaIdentifier, language: String) {
        createMangaFile(manga)
        write(replacedWords, to: replacedWordsURL(manga: manga, language: language))
    }

    /// The measured weights of a manga's dialogue lettering, the most recent last, so its bubbles are lettered alike.
    func dialogueWeights(manga: MangaIdentifier) -> [Double] {
        read(dialogueWeightsURL(manga: manga)) ?? []
    }

    func add(dialogueWeights weights: [Double], manga: MangaIdentifier) {
        guard !weights.isEmpty else { return }
        createMangaFile(manga)
        write(Array((dialogueWeights(manga: manga) + weights).suffix(50)), to: dialogueWeightsURL(manga: manga))
    }

    func batches() -> [Batch] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        return directories.flatMap { directory -> [Batch] in
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.lastPathComponent.hasPrefix("batch-") && $0.pathExtension == "json" }.compactMap { read($0) }
        }
    }

    func save(_ batch: Batch) {
        createMangaFile(batch.manga)
        write(batch, to: batchURL(batch))
    }

    func remove(_ batch: Batch) {
        try? FileManager.default.removeItem(at: batchURL(batch))
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: Self.directory)
    }

    func remove(manga: MangaIdentifier) {
        try? FileManager.default.removeItem(at: mangaDirectory(manga))
    }

    /// Removes translations of manga that aren't in the library and weren't translated for a while.
    func removeExpired() async {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: Self.directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for directory in directories {
            let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard Date().timeIntervalSince(modified ?? .distantPast) > Self.expiry else { continue }
            if let stored: StoredManga = read(directory.appendingPathComponent("manga.json")) {
                let inLibrary = await CoreDataManager.shared.container.performBackgroundTask { context in
                    CoreDataManager.shared.hasLibraryManga(mangaId: stored.id, context: context)
                }
                guard !inLibrary else { continue }
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// A short name for a file, as keys can be long and contain any character.
    nonisolated static func fileName(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension PageTranslationStore {
    private func mangaDirectory(_ manga: MangaIdentifier) -> URL {
        Self.directory.appendingPathComponent(Self.fileName("\(manga.sourceKey)\n\(manga.mangaKey)"))
    }

    private func mangaURL(_ manga: MangaIdentifier) -> URL {
        mangaDirectory(manga).appendingPathComponent("manga.json")
    }

    private func batchURL(_ batch: Batch) -> URL {
        mangaDirectory(batch.manga).appendingPathComponent("batch-\(Self.fileName(batch.id)).json")
    }

    private func glossaryURL(manga: MangaIdentifier, language: String) -> URL {
        mangaDirectory(manga).appendingPathComponent("glossary-\(Self.fileName(language)).json")
    }

    private func replacedWordsURL(manga: MangaIdentifier, language: String) -> URL {
        mangaDirectory(manga).appendingPathComponent("replaced-words-\(Self.fileName(language)).json")
    }

    private func dialogueWeightsURL(manga: MangaIdentifier) -> URL {
        mangaDirectory(manga).appendingPathComponent("dialogue-weights.json")
    }

    private func chapterURL(manga: MangaIdentifier, chapter: String) -> URL {
        mangaDirectory(manga).appendingPathComponent(Self.fileName(chapter) + ".json")
    }

    /// Creates the file that identifies a manga's directory, so expired translations can be checked against the library.
    private func createMangaFile(_ manga: MangaIdentifier) {
        if !FileManager.default.fileExists(atPath: mangaURL(manga).path) {
            write(StoredManga(id: manga), to: mangaURL(manga))
        }
    }

    private func read<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            // moved aside, so saving to the file doesn't replace the translations in it
            LogManager.logger.error("Failed to read page translations: \(error)")
            let corruptURL = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: corruptURL)
            try? FileManager.default.moveItem(at: url, to: corruptURL)
            return nil
        }
    }

    private func write(_ value: some Encodable, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        } catch {
            LogManager.logger.error("Failed to save page translation: \(error)")
        }
    }
}
