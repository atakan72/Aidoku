//
//  PageTranslator+Report.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import UIKit
import ZIPFoundation

@available(iOS 18.0, *)
extension PageTranslator {
    /// What was recognized and translated on a reported page, to check where its translation went wrong.
    private struct Report: Encodable {
        struct Line: Encodable {
            var text: String
            var rect: [Int]
        }

        struct Bubble: Encodable {
            var text: String
            var translation: String
            /// x, y, width and height in pixels of the original page.
            var rect: [Int]
            /// The recognized lines, to see how lettering was grouped.
            var lines: [Line]
        }

        var appVersion: String
        /// The model of the current settings, which may not be the one the page was translated with.
        var model: String
        var sourceLanguage: String
        var targetLanguage: String
        var sourceKey: String
        var mangaKey: String
        var chapterKey: String
        var page: Int
        var bubbles: [Bubble]
    }

    /// Shares a zip with a translated page and its original, the pages before and after it in a continuous reader,
    /// and the recognized and translated text of its bubbles.
    func shareReport(page: Page, original: UIImage, translated: UIImage, presenter: UIViewController) async {
        guard let url = await report(page: page, original: original, translated: translated) else { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = presenter.view
        controller.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX,
            y: presenter.view.bounds.midY,
            width: 0,
            height: 0
        )
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url)
        }
        presenter.present(controller, animated: true)
    }

    private func report(page: Page, original: UIImage, translated: UIImage) async -> URL? {
        let context = context
        var bubbles: [Report.Bubble] = []
        if
            let manga = context.manga,
            let key = Self.storageKey(page: page, language: context.target),
            let cgImage = original.cgImage,
            let stored = await PageTranslationStore.shared.page(manga: manga, chapter: page.chapterId, key: key),
            let blocks = stored.blocks(imageSize: CGSize(width: cgImage.width, height: cgImage.height))
        {
            func pixels(_ rect: CGRect) -> [Int] {
                let rect = rect.integral
                return [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)]
            }
            bubbles = blocks.indices.map { index in
                Report.Bubble(
                    text: stored.sourceTexts[index],
                    translation: stored.translations[index],
                    rect: pixels(blocks[index].rect),
                    lines: blocks[index].lines.map { Report.Line(text: $0.text, rect: pixels($0.rect)) }
                )
            }
        }
        let apiKey = Self.apiKey
        let report = Report(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            model: apiKey.isEmpty ? "on-device" : CloudTranslation.model(apiKey: apiKey, quality: AppSettings.reader.translationQuality.get()),
            sourceLanguage: context.sourceCode,
            targetLanguage: context.targetCode,
            sourceKey: page.sourceId,
            mangaKey: context.manga?.mangaKey ?? "",
            chapterKey: page.chapterId,
            page: page.index + 1,
            bubbles: bubbles
        )
        // the pages around it show lettering cut by its edges, and the story around it
        let neighbors = await self.neighbors(of: page) ?? PageNeighbors()
        return await Self.writeReport(report, original: original, translated: translated, neighbors: neighbors)
    }

    @concurrent
    private nonisolated static func writeReport(
        _ report: Report,
        original: UIImage,
        translated: UIImage,
        neighbors: PageNeighbors
    ) async -> URL? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Translation Report Page \(report.page)")
        let zipURL = directory.appendingPathExtension("zip")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: zipURL)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let images: [(name: String, image: UIImage?)] = [
                ("original", original),
                ("translated", translated),
                ("previous", neighbors.previous.map { UIImage(cgImage: $0) }),
                ("next", neighbors.next.map { UIImage(cgImage: $0) })
            ]
            for (name, image) in images {
                if let data = image?.jpegData(compressionQuality: 0.9) {
                    try data.write(to: directory.appendingPathComponent("\(name).jpg"))
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(report).write(to: directory.appendingPathComponent("report.json"))
            try FileManager.default.zipItem(at: directory, to: zipURL, shouldKeepParent: false)
            return zipURL
        } catch {
            LogManager.logger.error("Page translation report failed: \(error)")
            return nil
        }
    }
}
