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
enum PageTranslationStore {
    private struct StoredManga: Codable {
        var id: MangaIdentifier
    }

    /// Pages of a downloaded chapter sent to Claude as a Message Batch, waiting for their translations.
    struct Batch: Codable {
        var id: String
        var manga: MangaIdentifier
        var chapter: String
        /// The recognized pages by their keys, without translations.
        var pages: [String: PageTranslationLayout.StoredPage]
    }

    private static let directory = FileManager.default.applicationSupportDirectory.appendingPathComponent("PageTranslations")
    private static let expiry: TimeInterval = 30 * 24 * 60 * 60
    private static let lock = NSLock()

    static func pages(manga: MangaIdentifier, chapter: String) -> [String: PageTranslationLayout.StoredPage] {
        read(chapterURL(manga: manga, chapter: chapter)) ?? [:]
    }

    static func save(_ page: PageTranslationLayout.StoredPage, key: String, manga: MangaIdentifier, chapter: String) {
        // pages of a chapter can be saved from several tasks at once
        lock.lock()
        defer { lock.unlock() }
        createMangaFile(manga)
        var pages = pages(manga: manga, chapter: chapter)
        pages[key] = page
        write(pages, to: chapterURL(manga: manga, chapter: chapter))
    }

    /// The names and terms of a manga and their translations into a language, so they're translated the same on every page.
    static func glossary(manga: MangaIdentifier, language: String) -> [String] {
        read(glossaryURL(manga: manga, language: language)) ?? []
    }

    static func save(glossary: [String], manga: MangaIdentifier, language: String) {
        createMangaFile(manga)
        write(glossary, to: glossaryURL(manga: manga, language: language))
    }

    static func batches() -> [Batch] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return directories.flatMap { directory -> [Batch] in
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.lastPathComponent.hasPrefix("batch-") }.compactMap { read($0) }
        }
    }

    static func save(_ batch: Batch) {
        createMangaFile(batch.manga)
        write(batch, to: batchURL(batch))
    }

    static func remove(_ batch: Batch) {
        try? FileManager.default.removeItem(at: batchURL(batch))
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    static func remove(manga: MangaIdentifier) {
        try? FileManager.default.removeItem(at: mangaDirectory(manga))
    }

    /// Removes translations of manga that aren't in the library and weren't translated for a while.
    static func removeExpired() async {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for directory in directories {
            let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard Date().timeIntervalSince(modified ?? .distantPast) > expiry else { continue }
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
    static func fileName(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func mangaDirectory(_ manga: MangaIdentifier) -> URL {
        directory.appendingPathComponent(fileName("\(manga.sourceKey)\n\(manga.mangaKey)"))
    }

    private static func mangaURL(_ manga: MangaIdentifier) -> URL {
        mangaDirectory(manga).appendingPathComponent("manga.json")
    }

    private static func batchURL(_ batch: Batch) -> URL {
        mangaDirectory(batch.manga).appendingPathComponent("batch-\(fileName(batch.id)).json")
    }

    /// Creates the file that identifies a manga's directory, so expired translations can be checked against the library.
    private static func createMangaFile(_ manga: MangaIdentifier) {
        if !FileManager.default.fileExists(atPath: mangaURL(manga).path) {
            write(StoredManga(id: manga), to: mangaURL(manga))
        }
    }

    private static func glossaryURL(manga: MangaIdentifier, language: String) -> URL {
        mangaDirectory(manga).appendingPathComponent("glossary-\(fileName(language)).json")
    }

    private static func chapterURL(manga: MangaIdentifier, chapter: String) -> URL {
        mangaDirectory(manga).appendingPathComponent(fileName(chapter) + ".json")
    }

    private static func read<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func write(_ value: some Encodable, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        } catch {
            LogManager.logger.error("Failed to save page translation: \(error)")
        }
    }
}
