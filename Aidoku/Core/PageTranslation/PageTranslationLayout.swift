//
//  PageTranslationLayout.swift
//  Aidoku
//
//  Created by atakan72 on 12/10/26.
//

import CoreGraphics
import Foundation

/// Helpers for page translation that don't need UIKit, so they can be unit tested.
enum PageTranslationLayout {
    /// A line of recognized text, in image pixel coordinates (top left origin).
    struct Line: Equatable, Codable {
        var text: String
        var rect: CGRect
    }

    /// A group of lines that belong together, roughly one speech bubble.
    struct Block: Equatable, Codable {
        var text: String
        var lines: [Line]
        var rect: CGRect
        var lineHeight: CGFloat
        var isAllCaps: Bool

        /// The text to translate, in sentence case if it's lettered in all caps.
        var sourceText: String {
            isAllCaps ? sentenceCase(text) : text
        }

        /// The block with its coordinates multiplied, e.g. to convert between pixels and fractions of the page size.
        func scaled(x: CGFloat, y: CGFloat) -> Block {
            func scale(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX * x, y: rect.minY * y, width: rect.width * x, height: rect.height * y)
            }
            var block = self
            block.lines = lines.map { Line(text: $0.text, rect: scale($0.rect)) }
            block.rect = scale(rect)
            block.lineHeight = lineHeight * y
            return block
        }

        /// The block moved vertically, e.g. from an image stitched with its neighbors to the page.
        func offsetBy(dy: CGFloat) -> Block {
            var block = self
            block.lines = lines.map { Line(text: $0.text, rect: $0.rect.offsetBy(dx: 0, dy: dy)) }
            block.rect = rect.offsetBy(dx: 0, dy: dy)
            return block
        }

        /// The block with only its lines that are on a page (at least `minimumShare` of their height), for lettering cut
        /// by the page's edge: lines read from the neighboring page can stand apart from the rest (e.g. outside the bubble),
        /// which would widen the block there. Its text stays the whole block's.
        func part(in bounds: CGRect, minimumShare: CGFloat = 0) -> Block {
            let visible = lines.filter {
                let height = $0.rect.intersection(bounds).height
                return height >= 0.5 && height >= minimumShare * $0.rect.height
            }
            guard !visible.isEmpty, visible.count < lines.count else { return self }
            let part = PageTranslationLayout.block(from: visible)
            var block = self
            block.lines = part.lines
            block.rect = part.rect
            block.lineHeight = part.lineHeight
            return block
        }
    }

    /// A translated page, with positions in fractions of the page size, so it fits any scaled version of the page.
    struct StoredPage: Equatable, Codable {
        var aspectRatio: Double
        var blocks: [Block]
        var sourceTexts: [String]
        var translations: [String]

        init(blocks: [Block], sourceTexts: [String], translations: [String], imageSize: CGSize) {
            aspectRatio = imageSize.width / imageSize.height
            self.blocks = blocks.map { $0.scaled(x: 1 / imageSize.width, y: 1 / imageSize.height) }
            self.sourceTexts = sourceTexts
            self.translations = translations
        }

        /// The blocks on the page at the given size, or nil if it's another image (e.g. with borders cropped).
        func blocks(imageSize: CGSize) -> [Block]? {
            guard abs(aspectRatio / (imageSize.width / imageSize.height) - 1) < 0.02 else { return nil }
            return blocks.map { $0.scaled(x: imageSize.width, y: imageSize.height) }
        }
    }

    /// Converts a Vision normalized rect (bottom left origin) to image pixel coordinates (top left origin).
    static func imageRect(fromNormalized rect: CGRect, imageSize: CGSize) -> CGRect {
        CGRect(
            x: rect.minX * imageSize.width,
            y: (1 - rect.maxY) * imageSize.height,
            width: rect.width * imageSize.width,
            height: rect.height * imageSize.height
        )
    }

    /// Padding around a block's text that gets erased, relative to its line height.
    static let erasePadding: CGFloat = 0.4

    /// Merges lines that are vertically adjacent and horizontally overlapping into blocks.
    /// Lines on clearly different backgrounds (by line, see `background(of:imageSize:color:)`) are kept apart,
    /// e.g. a bubble's text and an aside lettered right next to the bubble (with more tolerance if one is mostly
    /// above the other, like lines in a bubble shaded from top to bottom).
    static func blocks(from lines: [Line], backgrounds: [LineBackground?] = []) -> [Block] {
        func background(_ index: Int) -> LineBackground? {
            backgrounds.indices.contains(index) ? backgrounds[index] : nil
        }
        var groups: [[Int]] = []
        for index in lines.indices.sorted(by: { lines[$0].rect.minY < lines[$1].rect.minY }) {
            let group = groups.lastIndex { group in
                let last = group[group.count - 1]
                return belongTogether(lines[last], lines[index])
                    && !areOnDifferentBackgrounds(background(last), background(index), rects: (lines[last].rect, lines[index].rect))
            }
            if let group {
                groups[group].append(index)
            } else {
                groups.append([index])
            }
        }

        var index = 0
        while index < groups.count {
            if let other = groups.indices.first(where: { $0 != index && canMerge(groups[$0], groups[index], lines: lines, background: background) }) {
                groups[min(index, other)] += groups[max(index, other)]
                groups.remove(at: max(index, other))
                index = 0
            } else {
                index += 1
            }
        }

        return groups.map { block(from: $0.map { lines[$0] }) }
    }

    /// Whether a line continues the one above it: close below it, overlapping it horizontally and at most twice as tall,
    /// and a line more than 1.6 times as tall only aligned with it, like a bubble's emphasized word
    /// (not a sound effect lettered at its corner).
    static func belongTogether(_ upper: Line, _ lower: Line) -> Bool {
        let height = min(upper.rect.height, lower.rect.height)
        let larger = max(upper.rect.height, lower.rect.height)
        guard height > 0, larger <= height * 2 else { return false }
        if larger > height * 1.6, !isAligned(upper.rect, lower.rect) {
            return false
        }
        let gap = lower.rect.minY - upper.rect.maxY
        let overlap = min(upper.rect.maxX, lower.rect.maxX) - max(upper.rect.minX, lower.rect.minX)
        return gap <= height && gap >= -height * 0.5 && overlap > 0
    }

    /// Whether one of two rects lies mostly above, below or beside the other (at least half of the narrower one, or of
    /// the shorter one), rather than just touching it at a corner.
    static func isAligned(_ first: CGRect, _ second: CGRect) -> Bool {
        let vertical = min(first.maxY, second.maxY) - max(first.minY, second.minY)
        return isInColumn(first, second) || vertical >= 0.5 * min(first.height, second.height)
    }

    /// Whether one of two rects lies mostly above or below the other (at least half of the narrower one).
    static func isInColumn(_ first: CGRect, _ second: CGRect) -> Bool {
        let horizontal = min(first.maxX, second.maxX) - max(first.minX, second.minX)
        return horizontal >= 0.5 * min(first.width, second.width)
    }

    /// Reading order: left to right within a row, otherwise top to bottom.
    static func isBefore(_ first: Line, _ second: Line) -> Bool {
        let verticalOverlap = min(first.rect.maxY, second.rect.maxY) - max(first.rect.minY, second.rect.minY)
        if verticalOverlap > min(first.rect.height, second.rect.height) / 2 {
            return first.rect.minX < second.rect.minX
        }
        return first.rect.minY < second.rect.minY
    }

    /// Sorts blocks in reading order: from top to bottom, and blocks side by side from left to right,
    /// or from right to left for manga.
    static func readingOrder(_ blocks: [Block], rightToLeft: Bool) -> [Block] {
        blocks.sorted { first, second in
            let overlap = min(first.rect.maxY, second.rect.maxY) - max(first.rect.minY, second.rect.minY)
            if overlap > min(first.rect.height, second.rect.height) / 2 {
                return rightToLeft ? first.rect.maxX > second.rect.maxX : first.rect.minX < second.rect.minX
            }
            return first.rect.minY < second.rect.minY
        }
    }

    /// Joins lines with spaces, merging words hyphenated across a line break.
    static func joinLines(_ lines: [String]) -> String {
        var result = ""
        for line in lines {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if
                result.hasSuffix("-"),
                result.dropLast().last?.isLetter == true,
                line.first?.isLetter == true
            {
                result.removeLast()
                result += line
            } else {
                result += result.isEmpty ? line : " " + line
            }
        }
        return result
    }

    static func isAllCaps(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        guard letters.count >= 2 else { return false }
        return Double(letters.filter(\.isUppercase).count) / Double(letters.count) >= 0.8
    }

    /// Converts ALL CAPS comic text to sentence case, which translates much better.
    static func sentenceCase(_ text: String) -> String {
        var words: [String] = []
        var capitalizeNext = true
        for word in text.lowercased().split(separator: " ") {
            var word = String(word)
            if word == "i" || word.hasPrefix("i'") || word.hasPrefix("i’") {
                word = "I" + word.dropFirst()
            }
            if let index = word.firstIndex(where: \.isLetter) {
                if capitalizeNext {
                    word.replaceSubrange(index...index, with: word[index].uppercased())
                }
                capitalizeNext = false
            }
            if let last = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)")).last, ".!?…".contains(last) {
                capitalizeNext = true
            }
            words.append(word)
        }
        return words.joined(separator: " ")
    }

    /// Median of the given channel values.
    static func median(_ values: [UInt8]) -> UInt8 {
        guard !values.isEmpty else { return 255 }
        return values.sorted()[values.count / 2]
    }

    /// Whether dark text is more readable than light text on the given color (components 0...1).
    static func prefersDarkText(red: CGFloat, green: CGFloat, blue: CGFloat) -> Bool {
        0.299 * red + 0.587 * green + 0.114 * blue > 0.5
    }

    /// The smallest font size (in pixels) that's still readable when the page is shown at screen width.
    static func minimumFontSize(imageWidth: CGFloat) -> CGFloat {
        max(8, imageWidth * 0.022)
    }

    /// Shrinks the font size from `maximum` until the text fits into `size`, but never below `minimum`.
    /// `measure` returns the wrapped text height and the width of the widest word for a font size.
    static func fittingFontSize(
        maximum: CGFloat,
        minimum: CGFloat,
        size: CGSize,
        measure: (CGFloat) -> (height: CGFloat, widestWord: CGFloat)
    ) -> CGFloat {
        let minimum = min(minimum, maximum)
        var fontSize = maximum
        while fontSize > minimum {
            let measured = measure(fontSize)
            if measured.height <= size.height && measured.widestWord <= size.width {
                return fontSize
            }
            fontSize = max(minimum, fontSize * 0.9)
        }
        return minimum
    }

    /// The smallest width between `minimum` and `maximum` at which the text keeps the height it has at `maximum`,
    /// so its lines are about equally long instead of one full line and a few words.
    static func balancedWidth(minimum: CGFloat, maximum: CGFloat, height: (CGFloat) -> CGFloat) -> CGFloat {
        let targetHeight = height(maximum)
        var low = min(minimum, maximum)
        var high = maximum
        while high - low > 1 {
            let mid = (low + high) / 2
            if height(mid) <= targetHeight {
                high = mid
            } else {
                low = mid
            }
        }
        return high
    }

    // MARK: - Language Model

    /// The English name of a language code, for prompts.
    static func languageName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    /// Instructions for translating comic pages from the `source` to the `target` language (language codes).
    /// With `extras`, the model also marks sound effects and adds new names and terms to the glossary (for capable models).
    static func languageModelInstructions(source: String, target: String, extras: Bool = false) -> String {
        let sourceName = languageName(source)
        let targetName = languageName(target)
        var instructions = """
            You are an experienced translator of manga, manhwa and comics from \(sourceName) into \(targetName).
            The input is the OCR text of the speech bubbles and captions of one page, numbered in reading order. \
            It can contain OCR mistakes, and a sentence can continue in the next bubble.
            Write \(targetName) like a professional comic translation: natural spoken language and idioms \
            instead of literal translations, with correct grammar.

            """
        if target == "de" {
            instructions += """
                Characters talk to each other with "du". Use "Sie" only for strangers in formal situations and for instructions \
                in books or signs.

                """
        } else {
            instructions += "Address people formally or informally the way a professional \(targetName) comic translation would.\n"
        }
        instructions += """
            Keep the tone (casual, emotional, funny, rude), names, honorifics and made-up terms. \
            Keep each translation about as short as the original. \
            Stuttering repeats the start of the translated word, not of the original one \
            (e.g. "E-EITHER WAY" becomes "J-JEDENFALLS" in German).

            """
        if source == "en" && target == "de" {
            let example = [
                ("Yeah, yeah.", "Jaja."),
                ("Make sure you eat", "Sieh zu, dass du"),
                ("everything, okay?", "alles aufisst, ja?"),
                ("What the hell are you doing?!", "Was zum Teufel machst du da?!")
            ]
            let input = example.enumerated().map { "\($0 + 1): \($1.0)" }
            let output = example.enumerated().map { "\($0 + 1): " + (extras ? "\($1.0) => " : "") + $1.1 }
            instructions += "\nExample input:\n" + input.joined(separator: "\n")
                + "\nExample output:\n" + output.joined(separator: "\n") + "\n"
        }
        if extras {
            instructions += """

                Put "SFX: " before the translation of sound effects drawn into the artwork (like "BANG" or "DOKI DOKI"), \
                e.g. "3: CRASH => SFX: Krach". Never mark text in speech bubbles as SFX, also not stuttering or short exclamations.
                If a number mixes a bubble's text with a sound effect lettered next to it, translate the bubble's text first \
                and put the sound effect's translation after it, e.g. "5: CRASH WHO'S THERE? => Wer ist da? SFX: Krach".
                Mark how the original lettering of a bubble looks, before its translation: "[bold]" for thick, heavy letters, \
                "[italic]" for slanted letters, "[shout]" for shouting or screaming (big, jagged or shaky letters, \
                often in a spiky bubble). Combine them if needed, e.g. "4: HELP! => [shout][italic] Hilfe!". \
                Most bubbles have normal lettering: only mark a bubble whose lettering clearly stands out from the other \
                bubbles of the page, not one that is just set in a bolder comic font.
                Use the glossary for names and terms that are in it. After the translations, write a line "Glossary:" \
                followed by new entries for the glossary, one per line: names, places and recurring terms of this page \
                as "original => translation", and which characters talk to each other formally or informally. \
                Leave out the glossary part if there's nothing new.

                """
        }
        // with the original text, translations of a page can be matched to their numbers when the model adds or skips one
        instructions += extras ? """

            Answer only with the translations, one line per number in the format "1: original => translation": \
            the text of the number as it is on the page, with OCR mistakes fixed, then " => " and its translation, \
            with one arrow per line, also for a bubble of several sentences. \
            Only the numbered texts get a line: never add one for text in the image without a number \
            (e.g. a sound effect OCR missed), and never skip a number. \
            OCR sometimes splits the lines of one bubble into several numbers. If you translate such a number \
            together with the one before it, write nothing after its arrow, e.g. "3: WITH SOME MAGIC =>". \

            """ : """

            Answer only with the translations, one line per number in the same format ("1: ..."). \
            OCR sometimes splits the lines of one bubble into several numbers. If you translate such a number \
            together with the one before it, write it with nothing after the colon, e.g. "3:". \

            """
        instructions += """
            Only do this within the same speech bubble; never put the translation of one bubble on another bubble's number. \
            If a number isn't lettering (OCR noise from the artwork, a watermark, scanlator credits, a page number), \
            write it unchanged. Short exclamations and questions in bubbles are lettering, translate them. \
            Don't add notes or explanations.
            """
        return instructions
    }

    /// Builds the prompt for one page: earlier lines for context, then the numbered bubbles to translate.
    /// The replaced words are used in their right forms, which replacing them afterwards can't do.
    static func languageModelPrompt(
        texts: [String],
        context: [(source: String, target: String)],
        glossary: [String] = [],
        replacedWords: [ReplacedWord] = []
    ) -> String {
        func singleLine(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        var prompt = ""
        if !glossary.isEmpty {
            prompt += "Glossary of this comic:\n" + glossary.joined(separator: "\n") + "\n\n"
        }
        if !replacedWords.isEmpty {
            prompt += "The reader wants these words in the translation replaced, in the right form:\n"
                + replacedWords.map { "\($0.word) => \($0.replacement)" }.joined(separator: "\n") + "\n\n"
        }
        if !context.isEmpty {
            prompt += "Earlier lines of the same comic, for context only:\n"
            for line in context {
                prompt += "\(singleLine(line.source)) => \(singleLine(line.target))\n"
            }
            prompt += "\n"
        }
        prompt += "Translate these speech bubbles:\n"
        for (index, text) in texts.enumerated() {
            prompt += "\(index + 1): \(singleLine(text))\n"
        }
        return prompt
    }

    /// Parses "1: text" lines (also "1.", "1)", "[1]") from the model output.
    /// Returns one entry per number from 1 to `count`, nil where the model gave no translation.
    /// An empty translation ("3:") means the text was translated together with the one before it.
    static func parseNumberedLines(_ output: String, count: Int) -> [String?] {
        var results: [Int: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            var rest = Substring(line.trimmingCharacters(in: .whitespaces))
            let isBracketed = rest.first == "["
            if isBracketed {
                rest = rest.dropFirst()
            }
            let digits = rest.prefix(while: \.isNumber)
            guard let number = Int(digits) else { continue }
            rest = rest.dropFirst(digits.count)
            if isBracketed {
                guard rest.first == "]" else { continue }
                rest = rest.dropFirst()
                if let separator = rest.first, ":.)-".contains(separator) {
                    rest = rest.dropFirst()
                }
            } else {
                guard let separator = rest.first, ":.)-".contains(separator) else { continue }
                rest = rest.dropFirst()
            }
            let text = rest
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"„“”"))
                .trimmingCharacters(in: .whitespaces)
            if (1...max(count, 1)).contains(number) {
                results[number] = text
            }
        }
        return (0..<count).map { results[$0 + 1] }
    }

    /// Parses "1: original => translation" lines, putting each translation on the number of the text it repeats:
    /// the model sometimes adds a line for text in the image that OCR missed, or skips one, which shifts the following ones.
    /// A line without an original stays on its number, as does one whose original isn't one of the texts near it
    /// (e.g. with an OCR mistake fixed beyond recognition) if no other translation was put there.
    static func parseAlignedLines(_ output: String, texts: [String]) -> [String?] {
        let lines = parseNumberedLines(output, count: texts.count)
        var results = [String?](repeating: nil, count: texts.count)
        var unmatched: [(number: Int, translation: String)] = []
        func unquoted(_ text: Substring) -> String {
            text.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"„“”"))
                .trimmingCharacters(in: .whitespaces)
        }
        for (number, line) in lines.enumerated() {
            guard let line else { continue }
            guard let arrow = line.range(of: "=>") else {
                if results[number] == nil {
                    results[number] = line
                }
                continue
            }
            let original = unquoted(line[..<arrow.lowerBound])
            // the closest number whose text it is, from where it was written, or else whose text it contains or is part of
            let candidates = [0, -1, 1, -2, 2, -3, 3].map { number + $0 }.filter { texts.indices.contains($0) && results[$0] == nil }
            let index = candidates.first { isSameText(original, texts[$0], allowsPart: false) }
                ?? candidates.first { isSameText(original, texts[$0]) }
            let translation = withoutRepeatedOriginals(unquoted(line[arrow.upperBound...]), of: texts[index ?? number], original: original)
            if let index {
                results[index] = translation
            } else {
                unmatched.append((number, translation))
            }
        }
        for line in unmatched where results[line.number] == nil {
            results[line.number] = line.translation
        }
        return results
    }

    /// Whether two texts are the same apart from case, punctuation, a few OCR mistakes, or one containing the other
    /// (the lines of a bubble that OCR split up).
    static func isSameText(_ text: String, _ other: String, allowsPart: Bool = true) -> Bool {
        func characters(_ text: String) -> [Character] {
            Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
        }
        let first = characters(text)
        let second = characters(other)
        guard !first.isEmpty, !second.isEmpty else { return first.isEmpty && second.isEmpty }
        if
            allowsPart,
            min(first.count, second.count) >= 4,
            String(first).contains(String(second)) || String(second).contains(String(first))
        {
            return true
        }
        // edit distance, row by row
        var previous = Array(0...second.count)
        for (row, character) in first.enumerated() {
            var current = [row + 1]
            for (column, otherCharacter) in second.enumerated() {
                current.append(min(previous[column + 1] + 1, current[column] + 1, previous[column] + (character == otherCharacter ? 0 : 1)))
            }
            previous = current
        }
        return previous[second.count] * 3 <= max(first.count, second.count)
    }

    /// Splits model output into the numbered translations and the new glossary entries after a "Glossary:" line.
    static func splitGlossary(_ output: String) -> (translations: String, glossary: [String]) {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let index = lines.firstIndex(where: { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "*#: ")) == "glossary" })
        else { return (output, []) }
        let glossary = lines[(index + 1)...]
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-•* ")) }
            .filter { !$0.isEmpty }
        return (lines[..<index].joined(separator: "\n"), Array(glossary))
    }

    /// Adds new glossary entries, replacing entries for the same term ("term => …"), and keeps the most recent `limit` ones.
    static func mergeGlossary(_ glossary: [String], with entries: [String], limit: Int = 80) -> [String] {
        func term(_ entry: String) -> String {
            (entry.components(separatedBy: "=>").first ?? entry).trimmingCharacters(in: .whitespaces).lowercased()
        }
        let newTerms = Set(entries.map(term))
        return Array((glossary.filter { !newTerms.contains(term($0)) } + entries).suffix(limit))
    }

    /// A word that is replaced in all translations of a manga, like autocorrect.
    struct ReplacedWord: Equatable, Codable {
        var word: String
        var replacement: String
    }

    /// Adds a replaced word, replacing an entry for the same word.
    static func adding(_ entry: ReplacedWord, to words: [ReplacedWord]) -> [ReplacedWord] {
        words.filter { $0.word.lowercased() != entry.word.lowercased() } + [entry]
    }

    /// Replaces whole words of a translation, ignoring case, in the case of the replaced word
    /// (all capitals or a capital first letter), as translations can be written in capitals or start a sentence.
    static func replacingWords(in text: String, with words: [ReplacedWord]) -> String {
        var text = text
        for entry in words where !entry.word.isEmpty {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: entry.word) + "(?![\\p{L}\\p{N}])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let range = Range(match.range, in: text) else { continue }
                let found = text[range]
                let replacement = if found.count > 1, found == found.uppercased(), found != found.lowercased() {
                    entry.replacement.uppercased()
                } else if found.first?.isUppercase == true {
                    entry.replacement.prefix(1).uppercased() + entry.replacement.dropFirst()
                } else {
                    entry.replacement
                }
                text.replaceSubrange(range, with: replacement)
            }
        }
        return text
    }

    /// Whether a block's translation is empty but no translated block's area (see `translationAreas` and `isLaidOut`) covers it:
    /// the model left it out, e.g. a sound effect OCR cut short, so its lettering is better kept than erased.
    static func isLeftOut(_ index: Int, blocks: [Block], translations: [String], areas: [CGRect]) -> Bool {
        func isEmpty(_ index: Int) -> Bool {
            translations[index].trimmingCharacters(in: .whitespaces).isEmpty
        }
        return isEmpty(index) && !blocks.indices.contains {
            $0 != index && isLaidOut(translations[$0]) && areas[$0].intersects(blocks[index].rect)
        }
    }

    /// Whether a translation can take the area of blocks translated with it: not empty, nor a sound effect's,
    /// which is only captioned.
    static func isLaidOut(_ translation: String) -> Bool {
        let text = letteringMarks(translation).text.trimmingCharacters(in: .whitespaces)
        return !text.isEmpty && soundEffect(text) == nil
    }

    /// The areas the translations can use: a block with an empty translation (translated together with another one,
    /// see `parseNumberedLines`) gives its area to the closest translated block before it, or else after it,
    /// if it's near and lettered alike (not a large sound effect next to a bubble), and not a sound effect's.
    static func translationAreas(blocks: [Block], translations: [String]) -> [CGRect] {
        func isEmpty(_ index: Int) -> Bool {
            translations[index].trimmingCharacters(in: .whitespaces).isEmpty
        }
        var areas = blocks.map(\.rect)
        for index in blocks.indices where isEmpty(index) {
            let neighbors = Array((0..<index).reversed()) + Array((index + 1)..<blocks.count)
            // not a sound effect's, which is only captioned: the text is then rather left out
            guard let target = neighbors.first(where: { !isEmpty($0) }), isLaidOut(translations[target]) else { continue }
            let smaller = min(blocks[index].lineHeight, blocks[target].lineHeight)
            let distance = 2 * smaller
            if
                max(blocks[index].lineHeight, blocks[target].lineHeight) <= 2 * smaller,
                areas[target].insetBy(dx: -distance, dy: -distance).intersects(blocks[index].rect)
            {
                areas[target] = areas[target].union(blocks[index].rect)
            }
        }
        return areas
    }
}

// MARK: - Lettering

extension PageTranslationLayout {
    /// The usual weight of a manga's dialogue lettering, as extra outline in percent of the font size: the median of
    /// the bubbles measured so far, once there are a few. Nil until then.
    static func usualDialogueWeight(_ weights: [Double]) -> CGFloat? {
        guard weights.count >= 5 else { return nil }
        return CGFloat(weights.sorted()[weights.count / 2])
    }

    /// The weight to draw a dialogue bubble with: the usual one of its manga, so bubbles measured a bit heavier or lighter
    /// (small lettering is hard to measure) look alike, unless it was measured clearly heavier or lighter (emphasis),
    /// or is marked bold where it was too small to measure (`matched` is the weight from the mark then).
    static func dialogueWeight(measured: CGFloat?, matched: CGFloat, usual: CGFloat?) -> CGFloat {
        guard let usual else { return matched }
        guard let measured else { return max(matched, usual) }
        return abs(measured - usual) > 1.5 ? measured : usual
    }

    /// The note before the prompt when the image of the page is sent with it.
    static let cloudImageNote = """
        The image of the page is attached. Use it to fix OCR mistakes and to see who is speaking. \
        If a line of a bubble is missing from its OCR text, translate it with the rest of the bubble.\n\n
        """

    /// Splits a recognized line, given as its words, where its words aren't on one line: Vision sometimes reads
    /// lettering next to a bubble's first line as part of it, e.g. a sound effect above it in larger letters.
    static func splitLine(words: [Line]) -> [Line] {
        func isOnSameLine(_ first: Line, _ second: Line) -> Bool {
            let height = min(first.rect.height, second.rect.height)
            let overlap = min(first.rect.maxY, second.rect.maxY) - max(first.rect.minY, second.rect.minY)
            return max(first.rect.height, second.rect.height) <= 1.8 * height && overlap >= 0.5 * height
        }
        var runs: [[Line]] = []
        for word in words {
            if let last = runs.last?.last, isOnSameLine(last, word) {
                runs[runs.count - 1].append(word)
            } else {
                runs.append([word])
            }
        }
        return runs.map { run in
            Line(text: run.map(\.text).joined(separator: " "), rect: run.dropFirst().reduce(run[0].rect) { $0.union($1.rect) })
        }
    }

    /// Whether a recognized line can be lettering: not speed lines, drips or hatching read as "IIl1|" or "/!",
    /// nor a line far too wide for its number of characters, nor a scanlation watermark with a web address.
    /// A lone "I" can be a line of a narrow bubble, see `keptLines`.
    static func isPlausible(_ line: Line) -> Bool {
        let characters = line.text.filter { $0.isLetter || $0.isNumber || $0 == "|" }
        let thin = characters.filter { "Il1|i".contains($0) }.count
        let isStrokes = line.text != "I" && line.text.allSatisfy { $0.isWhitespace || "Il1|i/\\!'".contains($0) }
        let widthPerCharacter = line.rect.width / CGFloat(max(1, line.text.count)) / max(1, line.rect.height)
        return line.text.contains { $0.isLetter || $0.isNumber } && !isStrokes
            && !(characters.count >= 3 && thin * 10 >= characters.count * 7) && widthPerCharacter <= 2.5
            && !containsWebAddress(line.text)
    }

    /// Whether the text contains a web address, like the watermarks and credits of scanlation groups
    /// ("discord.gg/abc", "READ AT WWW.SITE.COM").
    static func containsWebAddress(_ text: String) -> Bool {
        text.lowercased().split(whereSeparator: \.isWhitespace).contains { word in
            let host = (word.split(separator: "/").first ?? word).trimmingCharacters(in: .punctuationCharacters)
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            let isDomain = parts.count >= 2 && !parts.contains { $0.isEmpty }
                && (parts[0] == "www" || ["com", "net", "org", "gg", "io"].contains(parts[parts.count - 1]))
            return isDomain || word.contains("://")
        }
    }

    /// The recognized lines to translate: certain ones, and uncertain ones (often stylized lettering, or a lone letter
    /// like "I" in a narrow bubble, which can also be a stroke of the artwork) only as lines of a bubble with certain ones,
    /// also through other uncertain lines of it.
    static func keptLines(_ recognized: [(line: Line, confidence: Float)]) -> [Line] {
        func isCertain(_ item: (line: Line, confidence: Float)) -> Bool {
            item.confidence >= 0.4 && item.line.text.filter { $0.isLetter || $0.isNumber }.count >= 2
        }
        var kept = recognized.filter(isCertain).map(\.line)
        var uncertain = recognized.filter { !isCertain($0) }.map(\.line)
        while let index = uncertain.firstIndex(where: { line in kept.contains { belongTogether($0, line) || belongTogether(line, $0) } }) {
            kept.append(uncertain.remove(at: index))
        }
        return kept
    }

    /// Regions to read text in again: the rects of text, padded by their height, and merged where they overlap,
    /// so the words and lines of one bubble are read together.
    static func textRegions(_ rects: [CGRect], in bounds: CGRect) -> [CGRect] {
        var regions = rects.map { $0.insetBy(dx: -$0.height, dy: -0.5 * $0.height) }
        var merged = true
        while merged {
            merged = false
            for index in regions.indices.reversed() {
                if let other = regions.indices.first(where: { $0 < index && regions[$0].intersects(regions[index]) }) {
                    regions[other] = regions[other].union(regions.remove(at: index))
                    merged = true
                }
            }
        }
        return regions.map { $0.intersection(bounds).integral }.filter { !$0.isEmpty }
    }

    /// The parts of an image to recognize text in one at a time, at most twice as tall as wide: Vision handles images
    /// many times taller than wide (webtoon strips) badly, small lettering gets lost. Parts overlap by a quarter of the width,
    /// and each keeps only the lines with their center in its `core`, so every line is read once and whole.
    static func recognitionParts(imageSize: CGSize) -> [(rect: CGRect, core: Range<CGFloat>)] {
        let width = imageSize.width
        let height = imageSize.height
        guard width > 0, height > 2 * width else { return [(CGRect(origin: .zero, size: imageSize), 0..<height)] }
        let count = Int((height / (1.5 * width)).rounded(.up))
        let margin = (width / 4).rounded()
        return (0..<count).map { index in
            let top = (height * CGFloat(index) / CGFloat(count)).rounded()
            let bottom = (height * CGFloat(index + 1) / CGFloat(count)).rounded()
            let minY = max(0, top - margin)
            let maxY = min(height, bottom + margin)
            return (CGRect(x: 0, y: minY, width: width, height: maxY - minY), top..<bottom)
        }
    }

    /// The language to recognize lettering in: the given one as Vision names it (e.g. "en-US" for "en"),
    /// in the same script (Traditional or Simplified Chinese), or nil if Vision can't read it.
    @available(iOS 16.0, *)
    static func recognitionLanguage(for language: Locale.Language, supported: [Locale.Language]) -> Locale.Language? {
        func script(_ language: Locale.Language) -> Locale.Script? {
            Locale.Language(identifier: language.maximalIdentifier).script
        }
        let matches = supported.filter { $0.languageCode == language.languageCode }
        return matches.first { script($0) == script(language) } ?? matches.first
    }

    /// How the original lettering of a bubble looks, as the cloud model marks it before the translation.
    struct LetteringMarks: OptionSet, Equatable {
        let rawValue: Int
        static let bold = LetteringMarks(rawValue: 1)
        static let italic = LetteringMarks(rawValue: 2)
        static let shout = LetteringMarks(rawValue: 4)
    }

    /// The marks at the start of a translation, e.g. "[shout][italic] Hilfe!", and the translation without them.
    /// Marks within it (e.g. for lettering of another style grouped with the bubble) are left out.
    static func letteringMarks(_ translation: String) -> (marks: LetteringMarks, text: String) {
        let names: [(name: String, mark: LetteringMarks)] = [("[bold]", .bold), ("[italic]", .italic), ("[shout]", .shout)]
        var marks: LetteringMarks = []
        var text = Substring(translation.trimmingCharacters(in: .whitespaces))
        while let match = names.first(where: { text.lowercased().hasPrefix($0.name) }) {
            marks.insert(match.mark)
            text = text.dropFirst(match.name.count).drop(while: \.isWhitespace)
        }
        var rest = String(text)
        guard names.contains(where: { rest.range(of: $0.name, options: .caseInsensitive) != nil }) else { return (marks, rest) }
        // replaced by a space between words, and with the space before it at the end or before punctuation
        for (name, _) in names {
            while let range = rest.range(of: name, options: .caseInsensitive) {
                let previous = rest[..<range.lowerBound].last
                let next = rest[range.upperBound...].first
                let isBeforeWord = next.map { !$0.isWhitespace && !".,;:!?…)]}»”\"'。、！？".contains($0) } ?? false
                // not after an opening quote or bracket, nor in Chinese or Japanese, which have no spaces
                let isBetweenWords = isBeforeWord && next.map { $0.isLetter || $0.isNumber || "¡¿„“«(".contains($0) } ?? false
                    && previous.map { !$0.isWhitespace && !"„“«\"'([{¡¿—–-「『".contains($0) } ?? false
                    && ![previous, next].contains { $0?.unicodeScalars.first.map(isCJK) ?? false }
                let start = !isBeforeWord && previous == " " ? rest.index(before: range.lowerBound) : range.lowerBound
                rest.replaceSubrange(start..<range.upperBound, with: isBetweenWords ? " " : "")
            }
        }
        while rest.contains("  ") {
            rest = rest.replacingOccurrences(of: "  ", with: " ")
        }
        return (marks, rest.trimmingCharacters(in: .whitespaces))
    }

    /// Whether a character is Chinese or Japanese (ideographs, kana or full-width forms).
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x3000...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
    }

    /// A block with its text to translate and its translation.
    struct TranslatedBlock: Equatable {
        var block: Block
        var sourceText: String
        var translation: String
    }

    /// Splits off a sound effect grouped with a bubble's text (lettered right next to the bubble, about as large),
    /// which the model translates after the bubble's translation: its line is the first or last one of the block
    /// (see `soundEffectLine`), and becomes a block of its own after all others, which is kept like other sound effects.
    static func splittingSoundEffects(blocks: [Block], sourceTexts: [String], translations: [String]) -> [TranslatedBlock] {
        // the split-off sound effects go last, so the blocks keep their neighbors (see `translationAreas`)
        var effects: [TranslatedBlock] = []
        let split = blocks.indices.flatMap { index -> [TranslatedBlock] in
            let block = blocks[index]
            let translation = translations[index]
            let whole = [TranslatedBlock(block: block, sourceText: sourceTexts[index], translation: translation)]
            guard
                block.lines.count >= 2,
                case let unmarked = letteringMarks(translation).text,
                soundEffect(unmarked) == nil,
                translation.uppercased().components(separatedBy: "SFX:").count == 2,
                let mark = translation.range(of: "SFX:", options: .caseInsensitive),
                case let dialogue = translation[..<mark.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines),
                !letteringMarks(dialogue).text.isEmpty,
                case let effectTranslation = String(translation[mark.lowerBound...])
            else { return whole }
            // a sound effect whose line can't be told is left out, so it isn't drawn as part of the bubble
            guard let effectLine = soundEffectLine(of: block, translation: soundEffect(effectTranslation) ?? "") else {
                return [TranslatedBlock(block: block, sourceText: sourceTexts[index], translation: dialogue)]
            }
            let bubble = Self.block(from: block.lines.filter { $0 != effectLine })
            let effect = Self.block(from: [effectLine])
            effects.append(TranslatedBlock(block: effect, sourceText: effect.sourceText, translation: effectTranslation))
            return [TranslatedBlock(block: bubble, sourceText: bubble.sourceText, translation: dialogue)]
        }
        return split + effects
    }

    /// The line of a sound effect in a block with a bubble's text, or nil if it can't be told: the last or first line
    /// if it's what the translation says (an OCR mistake fixed), or else the only one of them lettered in another size
    /// or beside the lines between them. Of two lines, that's the larger one.
    static func soundEffectLine(of block: Block, translation: String) -> Line? {
        guard let first = block.lines.first, let last = block.lines.last, block.lines.count >= 2 else { return nil }
        if let line = [last, first].first(where: { isSameText($0.text, translation, allowsPart: false) }) {
            return line
        }
        guard block.lines.count >= 3 else {
            let (smaller, larger) = first.rect.height <= last.rect.height ? (first, last) : (last, first)
            return larger.rect.height >= 1.5 * smaller.rect.height ? larger : nil
        }
        let inner = Array(block.lines.dropFirst().dropLast())
        let heights = inner.map(\.rect.height).sorted()
        let height = heights[heights.count / 2]
        let minX = inner.map(\.rect.minX).min() ?? 0
        let maxX = inner.map(\.rect.maxX).max() ?? 0
        func standsApart(_ line: Line) -> Bool {
            max(line.rect.height, height) >= 1.5 * min(line.rect.height, height)
                || min(line.rect.maxX, maxX) - max(line.rect.minX, minX) < 0.5 * min(line.rect.width, maxX - minX)
        }
        let apart = [last, first].filter(standsApart)
        return apart.count == 1 ? apart[0] : nil
    }

    /// The translation of a sound effect without its "SFX:" mark, or nil if the translation isn't for a sound effect.
    static func soundEffect(_ translation: String) -> String? {
        guard translation.uppercased().hasPrefix("SFX:") else { return nil }
        return translation.dropFirst(4).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Grouping

extension PageTranslationLayout {
    /// Whether two groups of lines (indices of `lines`) are merged into one block: if their erased areas overlap, so
    /// translations aren't drawn on top of each other, padded as much as the smaller lettering, so a large sound effect
    /// next to a bubble stays apart from it. Lettering more than twice as tall isn't merged, like lines (also where it
    /// reaches into the bubble), nor lettering more than 1.6 times as tall at the corner of the other (see `isAligned`),
    /// except a large word above or below the rest of its bubble (e.g. a shout), nor are groups whose closest lines are
    /// on different backgrounds.
    /// Groups in one bubble a line apart within a sentence are merged, as OCR missed the line between them.
    static func canMerge(_ first: [Int], _ second: [Int], lines: [Line], background: (Int) -> LineBackground?) -> Bool {
        func lineHeight(_ group: [Int]) -> CGFloat {
            let heights = group.map { lines[$0].rect.height }.sorted()
            return heights[heights.count / 2]
        }
        func rect(_ group: [Int]) -> CGRect {
            group.dropFirst().reduce(lines[group[0]].rect) { $0.union(lines[$1].rect) }
        }
        let heights = (lineHeight(first), lineHeight(second))
        let (smaller, larger) = (min(heights.0, heights.1), max(heights.0, heights.1))
        let rects = (rect(first), rect(second))
        let (upper, lower) = rects.0.minY <= rects.1.minY ? rects : (rects.1, rects.0)
        let gap = lower.minY - upper.maxY
        let isCentered = abs(upper.midX - lower.midX) <= 0.5 * min(upper.width, lower.width)
        let isStacked = gap >= -0.25 * smaller && isCentered
        guard larger <= 2 * smaller || isStacked && larger <= 3 * smaller else { return false }

        let padding = smaller * erasePadding
        let overlaps = rects.0.insetBy(dx: -padding, dy: -padding).intersects(rects.1.insetBy(dx: -padding, dy: -padding))
        let isLineApart = larger <= 1.3 * smaller && gap >= 0 && gap <= 1.4 * larger && isCentered
        guard overlaps || isLineApart else { return false }

        let pairs = first.flatMap { line in second.map { (line, $0) } }
        func distance(_ pair: (Int, Int)) -> CGFloat {
            let (a, b) = (lines[pair.0].rect, lines[pair.1].rect)
            return max(0, a.minX - b.maxX, b.minX - a.maxX) + max(0, a.minY - b.maxY, b.minY - a.maxY)
        }
        guard let closest = pairs.min(by: { distance($0) < distance($1) }) else { return false }
        // far taller lettering only aligned with the closest line, unless it's above or below the rest of its bubble
        if larger > 1.6 * smaller, !isStacked, !isAligned(lines[closest.0].rect, lines[closest.1].rect) {
            return false
        }
        let backgrounds = (background(closest.0), background(closest.1))
        if overlaps {
            return !areOnDifferentBackgrounds(backgrounds.0, backgrounds.1, rects: (lines[closest.0].rect, lines[closest.1].rect))
        }
        // a line apart only in a bubble, a flat color around both, and only within a sentence (the upper text doesn't end
        // one, unlike separate bubbles stacked closely, nor does the lower one start with an ellipsis, continuing it)
        guard
            let firstBackground = backgrounds.0, let secondBackground = backgrounds.1,
            firstBackground.isFlat, secondBackground.isFlat, isSimilar(firstBackground.color, secondBackground.color)
        else { return false }
        let (upperGroup, lowerGroup) = rects.0.minY <= rects.1.minY ? (first, second) : (second, first)
        let quotes = CharacterSet(charactersIn: "\"'”’»)」』").union(.whitespaces)
        let upperText = block(from: upperGroup.map { lines[$0] }).text.trimmingCharacters(in: quotes)
        let openingQuotes = quotes.union(CharacterSet(charactersIn: "“‘«(「『"))
        let lowerText = block(from: lowerGroup.map { lines[$0] }).text.trimmingCharacters(in: openingQuotes)
        return upperText.last.map { !".!?…。！？".contains($0) } ?? false
            && lowerText.first.map { !".…".contains($0) } ?? false
    }

    /// The color around a line of text, and whether it's flat there (e.g. inside a bubble).
    struct LineBackground {
        var color: RGB
        /// The share of the background in that color.
        var flatness: Double
        var isFlat: Bool { flatness >= 0.75 }
    }

    /// A translation without the originals the model repeated in it, writing "original => translation" for each sentence
    /// of a bubble in one line, e.g. "Und? I ONLY PLAYED => Ich hab nur gespielt" (each part but the last ends with an original).
    /// `original` is the one before the first arrow.
    static func withoutRepeatedOriginals(_ translation: String, of text: String, original: String = "") -> String {
        let parts = translation.components(separatedBy: "=>")
        guard parts.count > 1 else { return translation }
        var previousOriginal = original
        var kept: [String] = []
        for (index, part) in parts.enumerated() {
            // an original starts after a sentence of the translation, at one that isn't in the previous original
            // (a name translated as itself, e.g. "Nein. Kaito! WHERE ARE YOU?" after "NO. KAITO!")
            let starts = part.indices.filter { position in
                position > part.startIndex && part[position].isWhitespace && ".!?…".contains(part[part.index(before: position)])
            }
            let start = index < parts.count - 1 ? starts.indices.first { position in
                let sentence = part[starts[position]..<(position + 1 < starts.count ? starts[position + 1] : part.endIndex)]
                return !isPart(sentence, of: previousOriginal) && isPart(part[starts[position]...], of: text)
            }.map { starts[$0] } : nil
            if let start {
                previousOriginal = String(part[start...])
            }
            kept.append(part[..<(start ?? part.endIndex)].trimmingCharacters(in: .whitespaces))
        }
        return kept.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Whether a text is in another one apart from case, punctuation and a few OCR mistakes.
    static func isPart(_ text: Substring, of other: String) -> Bool {
        let pattern = Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
        let target = Array(other.lowercased().filter { $0.isLetter || $0.isNumber })
        guard pattern.count >= 4 else { return false }
        // edit distance to the closest part of the other text, row by row
        var previous = [Int](repeating: 0, count: target.count + 1)
        for (row, character) in pattern.enumerated() {
            var current = [row + 1]
            for (column, otherCharacter) in target.enumerated() {
                current.append(min(previous[column + 1] + 1, current[column] + 1, previous[column] + (character == otherCharacter ? 0 : 1)))
            }
            previous = current
        }
        return (previous.min() ?? pattern.count) * 5 <= pattern.count
    }

    /// The background of a line, from a ring just outside its rect in the image, or nil if too little of it is in the image.
    static func background(of line: Line, imageSize: CGSize, color: (Int, Int) -> RGB) -> LineBackground? {
        let padding = max(2, 0.3 * line.rect.height)
        let ring = line.rect.insetBy(dx: -padding, dy: -padding)
        let bounds = CGRect(origin: .zero, size: imageSize)
        var samples: [RGB] = []
        func sample(_ x: CGFloat, _ y: CGFloat) {
            if bounds.contains(CGPoint(x: x, y: y)) {
                samples.append(color(Int(x), Int(y)))
            }
        }
        for x in stride(from: ring.minX, to: ring.maxX, by: 2) {
            sample(x, ring.minY)
            sample(x, ring.maxY)
        }
        for y in stride(from: ring.minY, to: ring.maxY, by: 2) {
            sample(ring.minX, y)
            sample(ring.maxX, y)
        }
        guard samples.count >= 8 else { return nil }
        let background = (median(samples.map { $0.0 }), median(samples.map { $0.1 }), median(samples.map { $0.2 }))
        let flatness = Double(samples.filter { isSimilar($0, background) }.count) / Double(samples.count)
        return LineBackground(color: background, flatness: flatness)
    }

    /// Whether two lines are on clearly different backgrounds, one of them flat, like a bubble and the page around it
    /// (not just shades of a gradient: both flat, they must differ more than when only one is, around an aside on artwork,
    /// and far more if one is mostly above the other, like lines in a bubble shaded from top to bottom).
    /// Lettering at the corner of a line on a flat background is apart from it on a background that isn't flat, whatever its color.
    static func areOnDifferentBackgrounds(_ first: LineBackground?, _ second: LineBackground?, rects: (CGRect, CGRect)? = nil) -> Bool {
        guard let first, let second, first.isFlat || second.isFlat else { return false }
        // e.g. an aside over artwork or across the bubble's edge, even if as light
        if let rects, !isAligned(rects.0, rects.1), !(first.isFlat && second.isFlat) {
            return true
        }
        let inColumn = rects.map { isInColumn($0.0, $0.1) } ?? false
        let tolerance = inColumn ? 2 * colorTolerance : first.isFlat && second.isFlat ? colorTolerance : colorTolerance / 2
        return !isSimilar(first.color, second.color, tolerance: tolerance)
    }

    /// The block of a group of lines, which mustn't be empty.
    static func block(from lines: [Line]) -> Block {
        let lines = lines.sorted(by: isBefore)
        let text = joinLines(lines.map(\.text))
        let heights = lines.map(\.rect.height).sorted()
        return Block(
            text: text,
            lines: lines,
            rect: lines.dropFirst().reduce(lines[0].rect) { $0.union($1.rect) },
            lineHeight: heights[heights.count / 2],
            isAllCaps: isAllCaps(text)
        )
    }
}
