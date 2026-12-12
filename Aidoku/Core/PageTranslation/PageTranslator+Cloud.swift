//
//  PageTranslator+Cloud.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import UIKit

@available(iOS 18.0, *)
extension PageTranslator {
    /// The API key for cloud translation, empty if there's none.
    static var apiKey: String {
        AppSettings.reader.translationApiToken.get().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the cloud model refused the API key, so pages are translated on this device.
    var isApiKeyInvalid: Bool {
        !Self.apiKey.isEmpty && invalidApiKey == Self.apiKey
    }

    /// Translates a page with Claude or an OpenRouter model if an API key is set, sending the page image along
    /// so the model can fix OCR mistakes and see who is speaking. Returns nil if there's no key or the request fails.
    func translateWithCloudModel(_ texts: [String], image: CGImage, context: Context) async -> [String]? {
        let apiKey = Self.apiKey
        guard !apiKey.isEmpty, !isApiKeyInvalid else { return nil }
        if Self.isOverMonthlyLimit {
            if !hasLoggedLimit {
                hasLoggedLimit = true
                LogManager.logger.info("Page translation: monthly limit reached, translating on this device")
            }
            return nil
        }

        var glossary: [String] = []
        var replacedWords: [PageTranslationLayout.ReplacedWord] = []
        if let manga = context.manga {
            glossary = await self.glossary(manga: manga, language: context.target)
            replacedWords = await PageTranslationStore.shared.replacedWords(manga: manga, language: context.target.minimalIdentifier)
        }
        let page = CloudTranslation.PageRequest(
            model: CloudTranslation.model(apiKey: apiKey, quality: AppSettings.reader.translationQuality.get()),
            instructions: PageTranslationLayout.languageModelInstructions(source: context.sourceCode, target: context.targetCode, extras: true),
            prompt: PageTranslationLayout.cloudImageNote
                + PageTranslationLayout.languageModelPrompt(
                    texts: texts,
                    context: recentTranslations,
                    glossary: glossary,
                    replacedWords: replacedWords
                ),
            jpegImage: await Self.jpegData(for: image)
        )
        guard let answer = await translate(page, apiKey: apiKey) else { return nil }
        if let cost = answer.cost {
            Self.record(cost: cost)
        }
        let split = PageTranslationLayout.splitGlossary(answer.text)
        if let manga = context.manga {
            await addToGlossary(split.glossary, manga: manga, language: context.target)
        }
        return await completed(
            PageTranslationLayout.parseAlignedLines(split.translations, texts: texts),
            texts: texts,
            output: answer.text,
            context: context
        )
    }

    /// Sends a page to the cloud model, and once more when it's busy, after the time it asks for.
    func translate(_ page: CloudTranslation.PageRequest, apiKey: String) async -> CloudTranslation.Answer? {
        do {
            return try await CloudTranslation.translate(page, apiKey: apiKey)
        } catch CloudTranslation.CloudTranslationError.rateLimited(let retryAfter) {
            LogManager.logger.info("Page translation: cloud model busy, trying again")
            try? await Task.sleep(for: .seconds(min(retryAfter ?? 5, 30)))
            do {
                return try await CloudTranslation.translate(page, apiKey: apiKey)
            } catch {
                handle(error, apiKey: apiKey)
                return nil
            }
        } catch {
            handle(error, apiKey: apiKey)
            return nil
        }
    }

    /// Logs a failed cloud request, and stops using the API key if it was refused.
    func handle(_ error: Error, apiKey: String) {
        if case CloudTranslation.CloudTranslationError.unauthorized = error {
            invalidApiKey = apiKey
        }
        LogManager.logger.error("Page translation with cloud model failed: \(error)")
    }

    /// The page as JPEG, scaled down to a size at which the lettering is still easy to read for the model.
    @concurrent
    nonisolated static func jpegData(for cgImage: CGImage) async -> Data? {
        let longEdge = CGFloat(max(cgImage.width, cgImage.height))
        let scale = min(1, 1568 / longEdge)
        let size = CGSize(width: (CGFloat(cgImage.width) * scale).rounded(), height: (CGFloat(cgImage.height) * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static var isOverMonthlyLimit: Bool {
        let limit = AppSettings.reader.translationMonthlyLimit.get()
        return limit > 0 && monthCost >= Double(limit)
    }

    /// What cloud translations cost this month.
    private static var monthCost: Double {
        AppSettings.reader.translationCostMonth.get() == CloudTranslation.currentMonth
            ? AppSettings.reader.translationMonthCost.get()
            : 0
    }

    /// Adds the cost of a translated page to the statistics.
    static func record(cost: Double) {
        AppSettings.reader.translationCost.set(AppSettings.reader.translationCost.get() + cost)
        AppSettings.reader.translationCostPages.set(AppSettings.reader.translationCostPages.get() + 1)
        AppSettings.reader.translationMonthCost.set(monthCost + cost)
        AppSettings.reader.translationCostMonth.set(CloudTranslation.currentMonth)
    }
}
