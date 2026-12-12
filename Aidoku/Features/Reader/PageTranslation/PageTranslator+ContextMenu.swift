//
//  PageTranslator+ContextMenu.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import UIKit

@available(iOS 18.0, *)
extension PageTranslator {
    /// Context menu actions for a shown page: show the original or the translation, translate the bubble at the point
    /// (in fractions of the page size) again, replace words, and report a bad translation. `setImage` shows another image of the page.
    func contextMenu(
        page: Page,
        image: UIImage,
        point: CGPoint,
        presenter: UIViewController,
        setImage: @escaping @MainActor (UIImage) -> Void
    ) -> UIMenu? {
        // split pages are cut from the translated page
        guard page.image == nil, context.sourceCode != context.targetCode else { return nil }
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

        return UIMenu(options: .displayInline, children: [
            UIAction(title: NSLocalizedString("SHOW_ORIGINAL"), image: UIImage(systemName: "eye")) { _ in
                setImage(original)
            },
            // the stored translation and the replaced words are read when the menu is shown
            UIDeferredMenuElement.uncached { completion in
                Task { @MainActor in
                    completion(await self.translationActions(at: point, page: page, original: original, presenter: presenter, setImage: setImage))
                }
            },
            UIAction(title: NSLocalizedString("REPORT_TRANSLATION"), image: UIImage(systemName: "exclamationmark.bubble")) { _ in
                Task {
                    await self.shareReport(page: page, original: original, translated: image, presenter: presenter)
                }
            }
        ])
    }

    /// Actions to translate the bubble at a point of the page again, if there's one,
    /// and to replace words in all translations of the manga, like autocorrect.
    private func translationActions(
        at point: CGPoint,
        page: Page,
        original: UIImage,
        presenter: UIViewController,
        setImage: @escaping @MainActor (UIImage) -> Void
    ) async -> [UIMenuElement] {
        var actions: [UIMenuElement] = []
        if let index = await bubble(at: point, page: page) {
            actions.append(UIAction(title: NSLocalizedString("RETRANSLATE_BUBBLE"), image: UIImage(systemName: "arrow.clockwise")) { _ in
                Task {
                    if let translated = await self.retranslateBubble(index, page: page, original: original) {
                        setImage(translated)
                    }
                }
            })
        }
        guard let manga else { return actions }
        let language = target.minimalIdentifier
        let words = await PageTranslationStore.shared.replacedWords(manga: manga, language: language)
        let setWords: @MainActor ([PageTranslationLayout.ReplacedWord]) -> Void = { newWords in
            Task {
                await PageTranslationStore.shared.save(replacedWords: newWords, manga: manga, language: language)
                // pages are rendered again with the words
                self.cache.removeAllObjects()
                if let translated = await self.translate(original, page: page) {
                    setImage(translated)
                }
            }
        }
        actions.append(UIAction(title: NSLocalizedString("REPLACE_WORD"), image: UIImage(systemName: "character.cursor.ibeam")) { _ in
            let alert = UIAlertController(
                title: NSLocalizedString("REPLACE_WORD"),
                message: NSLocalizedString("REPLACE_WORD_TEXT"),
                preferredStyle: .alert
            )
            alert.addTextField { $0.placeholder = NSLocalizedString("WORD") }
            alert.addTextField { $0.placeholder = NSLocalizedString("REPLACEMENT") }
            alert.addAction(UIAlertAction(title: NSLocalizedString("CANCEL"), style: .cancel))
            alert.addAction(UIAlertAction(title: NSLocalizedString("SAVE"), style: .default) { [weak alert] _ in
                let fields = (alert?.textFields ?? []).map { $0.text?.trimmingCharacters(in: .whitespaces) ?? "" }
                guard fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty else { return }
                setWords(PageTranslationLayout.adding(.init(word: fields[0], replacement: fields[1]), to: words))
            })
            presenter.present(alert, animated: true)
        })
        if !words.isEmpty {
            let removeActions = words.map { entry in
                UIAction(
                    title: "\(entry.word) → \(entry.replacement)",
                    subtitle: NSLocalizedString("TAP_TO_REMOVE"),
                    image: UIImage(systemName: "xmark")
                ) { _ in
                    setWords(words.filter { $0 != entry })
                }
            }
            actions.append(UIMenu(title: NSLocalizedString("REPLACED_WORDS"), image: UIImage(systemName: "list.bullet"), children: removeActions))
        }
        return actions
    }

    /// The index of the stored bubble at a point of the page, in fractions of its size.
    private func bubble(at point: CGPoint, page: Page) async -> Int? {
        guard
            let manga,
            let key = Self.storageKey(page: page, language: target),
            let stored = await PageTranslationStore.shared.page(manga: manga, chapter: page.chapterId, key: key)
        else { return nil }
        // the bubble is a bit larger than its text; lettering cut by the page's edge counts on the page with its center
        return stored.blocks.firstIndex(where: {
            (0...1).contains($0.rect.midY) && $0.rect.insetBy(dx: -0.03, dy: -0.02).contains(point)
        })
    }

    /// Translates a bubble again and returns the page rendered with its new translation.
    private func retranslateBubble(_ index: Int, page: Page, original: UIImage) async -> UIImage? {
        let context = context
        guard
            let manga = context.manga,
            let key = Self.storageKey(page: page, language: context.target),
            let cgImage = original.cgImage,
            var stored = await PageTranslationStore.shared.page(manga: manga, chapter: page.chapterId, key: key),
            stored.translations.indices.contains(index),
            let translation = await translateTexts([stored.sourceTexts[index]], image: cgImage, context: context)?.first
        else { return nil }
        stored.translations[index] = translation
        await PageTranslationStore.shared.save(stored, key: key, manga: manga, chapter: page.chapterId)
        cache.removeObject(forKey: Self.cacheKey(page: page, image: original, language: context.target) as NSString)
        return await translate(original, page: page)
    }
}
