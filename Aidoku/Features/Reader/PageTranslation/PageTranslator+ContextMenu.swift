//
//  PageTranslator+ContextMenu.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import UIKit

@available(iOS 18.0, *)
extension PageTranslator {
    /// Context menu actions for a shown page: show the original or the translation, fix the translation of the bubble
    /// at the point (in fractions of the page size), and report a bad translation. `setImage` shows another image of the page.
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

        var actions: [UIMenuElement] = [
            UIAction(title: NSLocalizedString("SHOW_ORIGINAL"), image: UIImage(systemName: "eye")) { _ in
                setImage(original)
            }
        ]
        if AppSettings.reader.translationEditing.get() {
            // the stored translation of the page is read when the menu is shown
            actions.append(UIDeferredMenuElement.uncached { completion in
                Task { @MainActor in
                    completion(await self.bubbleActions(at: point, page: page, original: original, presenter: presenter, setImage: setImage))
                }
            })
        }
        actions.append(
            UIAction(title: NSLocalizedString("REPORT_TRANSLATION"), image: UIImage(systemName: "exclamationmark.bubble")) { _ in
                Task {
                    await self.shareReport(page: page, original: original, translated: image, presenter: presenter)
                }
            }
        )
        return UIMenu(options: .displayInline, children: actions)
    }

    /// Actions to fix the translation of the bubble at a point of the page, if there's one.
    private func bubbleActions(
        at point: CGPoint,
        page: Page,
        original: UIImage,
        presenter: UIViewController,
        setImage: @escaping @MainActor (UIImage) -> Void
    ) async -> [UIMenuElement] {
        guard let bubble = await bubble(at: point, page: page) else { return [] }
        let setTranslation: @MainActor (String?) -> Void = { text in
            Task {
                if let translated = await self.changeTranslation(of: bubble.index, to: text, page: page, original: original) {
                    setImage(translated)
                }
            }
        }
        return [
            UIAction(title: NSLocalizedString("RETRANSLATE_BUBBLE"), image: UIImage(systemName: "arrow.clockwise")) { _ in
                setTranslation(nil)
            },
            UIAction(title: NSLocalizedString("EDIT_TRANSLATION"), image: UIImage(systemName: "pencil")) { _ in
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
            }
        ]
    }

    /// The stored page and the index of the bubble at a point of the page, in fractions of its size.
    private func bubble(at point: CGPoint, page: Page) async -> (index: Int, page: PageTranslationLayout.StoredPage)? {
        guard
            let manga,
            let key = Self.storageKey(page: page, language: target),
            let stored = await PageTranslationStore.shared.page(manga: manga, chapter: page.chapterId, key: key),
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
        let context = context
        guard
            let manga = context.manga,
            let key = Self.storageKey(page: page, language: context.target),
            let cgImage = original.cgImage,
            var stored = await PageTranslationStore.shared.page(manga: manga, chapter: page.chapterId, key: key),
            stored.translations.indices.contains(index)
        else { return nil }
        if let text {
            stored.translations[index] = text
        } else if let translation = await translateTexts([stored.sourceTexts[index]], image: cgImage, context: context)?.first {
            stored.translations[index] = translation
        } else {
            return nil
        }
        await PageTranslationStore.shared.save(stored, key: key, manga: manga, chapter: page.chapterId)
        cache.removeObject(forKey: Self.cacheKey(page: page, image: original, language: context.target) as NSString)
        return await translate(original, page: page)
    }
}
