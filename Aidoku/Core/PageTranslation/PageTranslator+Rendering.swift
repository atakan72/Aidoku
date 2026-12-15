//
//  PageTranslator+Rendering.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import UIKit

@available(iOS 18.0, *)
extension PageTranslator {
    struct DrawnText {
        var text: NSString
        var rect: CGRect
        var attributes: [NSAttributedString.Key: Any]
        /// The color of an outline around the text, for text on artwork.
        var outline: UIColor?
        /// The color at the bottom of text shaded from its color at the top.
        var bottomColor: UIColor?
        /// Where the lines of text in two colors change to `bottomColor`, as a fraction of the lines, nil if it's shaded gradually.
        var bottomColorStart: CGFloat?
        /// A glow around the text, as wide as around the original lettering.
        var glow: (color: UIColor, width: CGFloat)?
    }

    /// What translations are lettered with: their language, and the usual weight of the manga's dialogue lettering.
    struct Lettering {
        var locale: Locale
        var dialogueWeight: CGFloat?
    }

    /// Draws the translations over the page. Returns it with the weights measured from its dialogue lettering.
    nonisolated static func render(
        _ cgImage: CGImage,
        blocks: [PageTranslationLayout.Block],
        sourceTexts: [String],
        translations: [String],
        lettering: Lettering
    ) -> (image: CGImage, dialogueWeights: [Double])? {
        let locale = lettering.locale
        let width = cgImage.width
        let height = cgImage.height
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        // the original lettering is erased directly in the pixels, then the translations are drawn on top
        // opaque like the original page, so the edges of pages next to each other don't show a seam when scaled
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: (isOpaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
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
        let split = PageTranslationLayout.splittingSoundEffects(blocks: blocks, sourceTexts: sourceTexts, translations: translations)
        let blocks = split.map(\.block)
        let sourceTexts = split.map(\.sourceText)
        let translations = split.map(\.translation)
        let lineHeights = blocks.map(\.lineHeight).sorted()
        let medianLineHeight = lineHeights.isEmpty ? 0 : lineHeights[lineHeights.count / 2]
        // the lower median, so a large sign or title isn't the usual size on a page with just one bubble besides it
        let lowerMedianLineHeight = lineHeights.isEmpty ? 0 : lineHeights[(lineHeights.count - 1) / 2]

        // lettering cut by the page's edge is erased by its lines on the page, and laid out by those mostly on it
        let erasedParts = blocks.map { $0.part(in: bounds) }
        let parts = blocks.map { $0.part(in: bounds, minimumShare: 0.25) }
        let translationAreas = PageTranslationLayout.translationAreas(blocks: parts, translations: translations)
        var texts: [DrawnText] = []
        var dialogueWeights: [Double] = []
        for (index, block) in erasedParts.enumerated() {
            let (marks, unmarked) = PageTranslationLayout.letteringMarks(translations[index])
            let translation = unmarked.trimmingCharacters(in: .whitespacesAndNewlines)
            // lettering cut by the edge to the next or previous page is translated on the page with its center,
            // and decided on by the whole block, so both pages treat it alike
            let isTranslatedHere = bounds.contains(CGPoint(x: blocks[index].rect.midX, y: blocks[index].rect.midY))
            let lineHeight = blocks[index].lineHeight
            // sound effects are part of the artwork, so like scanlations, keep them and add a small translation below
            func addCaption(_ translation: String) {
                guard isTranslatedHere else { return }
                if let caption = keptCaption(translation, source: sourceTexts[index], for: parts[index].rect, bounds: bounds, locale: locale) {
                    texts.append(caption)
                }
            }
            if let soundEffect = PageTranslationLayout.soundEffect(translation) {
                addCaption(soundEffect)
                continue
            }
            // skip text that didn't change (names), also if just its punctuation did
            func letters(_ text: String) -> String {
                text.lowercased().filter(\.isLetter)
            }
            guard
                letters(translation) != letters(sourceTexts[index]),
                !PageTranslationLayout.isLeftOut(index, blocks: parts, translations: translations, areas: translationAreas)
            else { continue }

            // a tall line of OCR noise in the block doesn't widen the area much
            let padding = min(block.lineHeight, 2 * medianLineHeight) * PageTranslationLayout.erasePadding
            let area = block.rect.insetBy(dx: -padding, dy: -padding).intersection(bounds).integral
            guard !area.isEmpty else { continue }

            // edges of the page that cut the lettering, which aren't its background
            let cutEdges = (
                top: blocks[index].rect.minY < 0 && area.minY <= bounds.minY,
                bottom: blocks[index].rect.maxY > bounds.maxY && area.maxY >= bounds.maxY
            )
            let background = Self.background(of: area, lettering: block.rect.intersection(bounds).integral, cutEdges: cutEdges, in: bitmap)
            // on artwork around it, text on a flat color is still erased like that if it's in a closed bubble (e.g. round or shaded)
            let plainErasure = background.isPlain || background.mayBeInBubble
                ? erasePlain(bitmap, block: block, area: area, background: background.color, requiresBubble: !background.isPlain)
                : nil
            // lettering far larger than the dialogue on artwork (e.g. a sign) is part of the artwork like a sound effect,
            // which erasing would smear
            if plainErasure == nil, lineHeight >= max(0.1 * bounds.width, 3 * lowerMedianLineHeight) {
                addCaption(translation)
                continue
            }
            let isLarge = lineHeight >= 1.4 * medianLineHeight
            let erasure = plainErasure ?? eraseArtwork(
                bitmap,
                block: block,
                area: area,
                background: background.color,
                cutEdges: cutEdges,
                keepsDetailedLettering: isLarge
            )
            // the text was translated together with another block, or is translated on the neighboring page
            guard !translation.isEmpty, isTranslatedHere else { continue }
            // large lettering drawn into detailed artwork is kept, like a sound effect
            if erasure.isKept {
                texts.append(caption(translation, for: parts[index].rect, bounds: bounds, locale: locale))
                continue
            }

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

            // a shout only in large letters, like the original lettering: the model also takes lettering in a spiky
            // bubble for shouting, and an exclamation mark alone (e.g. in a bubble open to the page's margin) isn't one
            let isExclaimed = block.text.contains("!")
            let kind: LetteringKind = if erasure.isBox {
                .narration
            } else if (marks.contains(.shout) || isExclaimed) && isLarge {
                .shout
            } else {
                .dialogue
            }
            // lettering with an outline or glow of its own stands out by it
            let color = erasure.band?.stroke ?? PageTranslationLayout.textColor(inkColor: erasure.inkColor, background: background.color)
            let bottomColor = erasure.bottomInkColor.map { PageTranslationLayout.textColor(inkColor: $0, background: background.color) }
            let translatedText = block.isAllCaps ? translation.uppercased(with: locale) : translation
            var match = matchFont(block: block, erasure: erasure, kind: kind, marks: marks, text: translatedText)
            // dialogue of a manga is usually lettered alike
            if kind == .dialogue, match.style.name != nil {
                if let measured = match.measuredWeight {
                    dialogueWeights.append(Double(measured))
                }
                match.style.extraWeight = PageTranslationLayout.dialogueWeight(
                    measured: match.measuredWeight,
                    matched: match.style.extraWeight,
                    usual: lettering.dialogueWeight
                )
            }
            func uiColor(_ color: PageTranslationLayout.RGB) -> UIColor {
                UIColor(red: CGFloat(color.0) / 255, green: CGFloat(color.1) / 255, blue: CGFloat(color.2) / 255, alpha: 1)
            }
            let (text, laidOutRect, attributes) = layOutText(
                translatedText,
                in: layoutArea,
                style: match.style,
                fontSizes: min(PageTranslationLayout.minimumFontSize(imageWidth: bounds.width), match.fontSize)...match.fontSize,
                locale: locale,
                color: uiColor(color)
            )
            // on the page, also for lettering cut by its edge
            let textRect = CGRect(
                x: min(max(laidOutRect.minX, 0), max(0, bounds.maxX - laidOutRect.width)),
                y: min(max(laidOutRect.minY, 0), max(0, bounds.maxY - laidOutRect.height)),
                width: laidOutRect.width,
                height: laidOutRect.height
            )
            // on artwork, an outline keeps the text readable where it covers more than the erased area,
            // and lettering with an outline of its own keeps its color
            let outline: PageTranslationLayout.RGB? = if let band = erasure.band, !band.isGlow {
                band.color
            } else if plainErasure != nil || background.isTexture {
                nil
            } else {
                PageTranslationLayout.textColor(inkColor: nil, background: color)
            }
            texts.append(.init(
                text: text as NSString,
                rect: textRect,
                attributes: attributes,
                outline: outline.map(uiColor),
                bottomColor: bottomColor.map(uiColor),
                bottomColorStart: erasure.bottomInkStart,
                glow: erasure.band.flatMap { $0.isGlow ? (uiColor($0.color), $0.width) : nil }
            ))
        }

        // the text is drawn with UIKit, whose origin is at the top
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        for text in texts {
            draw(text, in: context)
        }
        UIGraphicsPopContext()
        return context.makeImage().map { ($0, dialogueWeights) }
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
        if let glow = text.glow {
            // a blurred shadow fades out, so it's drawn twice to be as strong as the original glow near the letters
            let shadow = NSShadow()
            shadow.shadowColor = glow.color
            shadow.shadowBlurRadius = 1.5 * glow.width
            var attributes = text.attributes
            attributes[.shadow] = shadow
            for _ in 0..<2 {
                text.text.draw(with: text.rect, options: .usesLineFragmentOrigin, attributes: attributes, context: nil)
            }
        }
        var colors = [text.attributes[.foregroundColor] as? UIColor, text.bottomColor].compactMap { $0?.cgColor }
        var locations: [CGFloat] = [0, 1]
        // lines in two colors change color between two lines, at about the same place as in the original
        if let start = text.bottomColorStart, let font = text.attributes[.font] as? UIFont, colors.count == 2 {
            let lines = max(1, (text.rect.height / font.lineHeight).rounded())
            let line = min(max((start * lines).rounded(), 1), max(1, lines - 1))
            colors = [colors[0], colors[0], colors[1], colors[1]]
            locations = [0, line / lines, line / lines, 1]
        }
        guard
            colors.count >= 2,
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations)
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

    /// The background around lettering, from the border of its erase area.
    struct AreaBackground {
        /// The median color of the border.
        var color: PageTranslationLayout.RGB
        /// Whether the lettering is on a flat color, which it's erased with.
        var isPlain: Bool
        /// Whether the lettering is on a flat color that runs into artwork, e.g. a tight bubble at the edge of a panel,
        /// which is erased like plain if it's in a closed bubble.
        var mayBeInBubble: Bool
        /// E.g. paper texture, where text needs no outline.
        var isTexture: Bool
    }

    /// The background of an erase area, leaving out edges of the page that cut the lettering.
    private nonisolated static func background(
        of area: CGRect,
        lettering letteringRect: CGRect,
        cutEdges: (top: Bool, bottom: Bool),
        in bitmap: Bitmap
    ) -> AreaBackground {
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
        var textSamples = 0
        var textBackground = 0
        for y in stride(from: Int(letteringRect.minY), to: Int(letteringRect.maxY), by: 2) {
            for x in stride(from: Int(letteringRect.minX), to: Int(letteringRect.maxX), by: 2) {
                textSamples += 1
                textBackground += isBackground(bitmap.color(x, y)) ? 1 : 0
            }
        }
        let borderBackground = samples.filter(isBackground).count
        // the median is a color of the page, not a mix of a bubble and the artwork around an aside lettered across its edge,
        // which few samples are close to, and fewer still very close (e.g. 3% within 10 and 1% within 5 of it on a page,
        // but 16% and 9% on a halftone bubble)
        let nearMedian = samples.filter { PageTranslationLayout.isSimilar($0, background, tolerance: PageTranslationLayout.colorTolerance / 4) }
        let atMedian = nearMedian.filter { PageTranslationLayout.isSimilar($0, background, tolerance: PageTranslationLayout.colorTolerance / 8) }
        let isOnPage = nearMedian.count * 10 >= samples.count && atMedian.count * 10 >= nearMedian.count * 4
        return AreaBackground(
            color: background,
            isPlain: !isShaded && (borderBackground * 10 >= samples.count * 7
                || (borderBackground * 2 >= samples.count && textBackground * 10 >= textSamples * 4)),
            mayBeInBubble: !isShaded && isOnPage && textBackground * 10 >= textSamples * 4,
            isTexture: samples.filter {
                PageTranslationLayout.isSimilar($0, background, tolerance: 2 * PageTranslationLayout.colorTolerance)
            }.count * 10 >= samples.count * 9
        )
    }

    /// The caption for lettering kept on the page, or nil if it has no translation of its own
    /// (e.g. a name where the model only fixed an OCR mistake).
    private nonisolated static func keptCaption(
        _ translation: String,
        source: String,
        for rect: CGRect,
        bounds: CGRect,
        locale: Locale
    ) -> DrawnText? {
        guard !translation.isEmpty, !PageTranslationLayout.isSameText(translation, source, allowsPart: false) else { return nil }
        return caption(translation, for: rect, bounds: bounds, locale: locale)
    }

    /// A small translation below lettering that is kept, like scanlations add to sound effects
    /// (above it at the bottom of the page).
    private nonisolated static func caption(_ translation: String, for rect: CGRect, bounds: CGRect, locale: Locale) -> DrawnText {
        let fontSize = PageTranslationLayout.minimumFontSize(imageWidth: bounds.width) * 1.2
        let width = max(rect.width, bounds.width / 4)
        var area = CGRect(x: rect.midX - width / 2, y: rect.maxY, width: width, height: 3 * fontSize)
        if area.maxY > bounds.maxY {
            area.origin.y = rect.minY - area.height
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
        return DrawnText(text: text as NSString, rect: textRect, attributes: attributes, outline: .white)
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
