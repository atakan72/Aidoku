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
    static func blocks(from lines: [Line]) -> [Block] {
        var groups: [[Line]] = []
        for line in lines.sorted(by: { $0.rect.minY < $1.rect.minY }) {
            if let index = groups.lastIndex(where: { belongTogether($0[$0.count - 1], line) }) {
                groups[index].append(line)
            } else {
                groups.append([line])
            }
        }

        // merge groups whose erased areas overlap, so translations are never drawn on top of each other
        func area(_ group: [Line]) -> CGRect {
            let rect = group.dropFirst().reduce(group[0].rect) { $0.union($1.rect) }
            let padding = (group.map(\.rect.height).min() ?? 0) * erasePadding
            return rect.insetBy(dx: -padding, dy: -padding)
        }
        var index = 0
        while index < groups.count {
            if let other = groups.indices.first(where: { $0 != index && area(groups[$0]).intersects(area(groups[index])) }) {
                groups[min(index, other)] += groups[max(index, other)]
                groups.remove(at: max(index, other))
                index = 0
            } else {
                index += 1
            }
        }

        return groups.map { group in
            let group = group.sorted(by: isBefore)
            let text = joinLines(group.map(\.text))
            let heights = group.map(\.rect.height).sorted()
            return Block(
                text: text,
                lines: group,
                rect: group.dropFirst().reduce(group[0].rect) { $0.union($1.rect) },
                lineHeight: heights[heights.count / 2],
                isAllCaps: isAllCaps(text)
            )
        }
    }

    static func belongTogether(_ upper: Line, _ lower: Line) -> Bool {
        let height = min(upper.rect.height, lower.rect.height)
        guard height > 0, max(upper.rect.height, lower.rect.height) <= height * 2 else { return false }
        let gap = lower.rect.minY - upper.rect.maxY
        let overlap = min(upper.rect.maxX, lower.rect.maxX) - max(upper.rect.minX, lower.rect.minX)
        return gap <= height && gap >= -height * 0.5 && overlap > 0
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
            Keep each translation about as short as the original.

            """
        if source == "en" && target == "de" {
            instructions += """

                Example input:
                1: Yeah, yeah.
                2: Make sure you eat
                3: everything, okay?
                4: What the hell are you doing?!
                Example output:
                1: Jaja.
                2: Sieh zu, dass du
                3: alles aufisst, ja?
                4: Was zum Teufel machst du da?!

                """
        }
        if extras {
            instructions += """

                Put "SFX: " before the translation of sound effects drawn into the artwork (like "BANG" or "DOKI DOKI"), \
                e.g. "3: SFX: Krach". Never mark text in speech bubbles as SFX, also not stuttering or short exclamations.
                Mark how the original lettering of a bubble looks, before its translation: "[bold]" for thick, heavy letters, \
                "[italic]" for slanted letters, "[shout]" for shouting or screaming (big, jagged or shaky letters, \
                often in a spiky bubble). Combine them if needed, e.g. "4: [shout][italic] Hilfe!". \
                Most bubbles have normal lettering: only mark a bubble whose lettering clearly stands out from the other \
                bubbles of the page, not one that is just set in a bolder comic font.
                Use the glossary for names and terms that are in it. After the translations, write a line "Glossary:" \
                followed by new entries for the glossary, one per line: names, places and recurring terms of this page \
                as "original => translation", and which characters talk to each other formally or informally. \
                Leave out the glossary part if there's nothing new.

                """
        }
        instructions += """

            Answer only with the translations, one line per number in the same format ("1: ..."). \
            OCR sometimes splits the lines of one bubble into several numbers. If you translate such a number \
            together with the one before it, write it with nothing after the colon, e.g. "3:". \
            Only do this within the same speech bubble; never put the translation of one bubble on another bubble's number. \
            If a number isn't lettering (OCR noise from the artwork, a watermark, scanlator credits, a page number), \
            write it unchanged. Short exclamations and questions in bubbles are lettering, translate them. \
            Don't add notes or explanations.
            """
        return instructions
    }

    /// Builds the prompt for one page: earlier lines for context, then the numbered bubbles to translate.
    static func languageModelPrompt(texts: [String], context: [(source: String, target: String)], glossary: [String] = []) -> String {
        func singleLine(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        var prompt = ""
        if !glossary.isEmpty {
            prompt += "Glossary of this comic:\n" + glossary.joined(separator: "\n") + "\n\n"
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

    /// The areas the translations can use: a block with an empty translation (translated together with another one,
    /// see `parseNumberedLines`) gives its area to the closest translated block before it, or else after it, if it's near.
    static func translationAreas(blocks: [Block], translations: [String]) -> [CGRect] {
        func isEmpty(_ index: Int) -> Bool {
            translations[index].trimmingCharacters(in: .whitespaces).isEmpty
        }
        var areas = blocks.map(\.rect)
        for index in blocks.indices where isEmpty(index) {
            let distance = 2 * blocks[index].lineHeight
            let neighbors = Array((0..<index).reversed()) + Array((index + 1)..<blocks.count)
            if
                let target = neighbors.first(where: { !isEmpty($0) }),
                areas[target].insetBy(dx: -distance, dy: -distance).intersects(blocks[index].rect)
            {
                areas[target] = areas[target].union(blocks[index].rect)
            }
        }
        return areas
    }

    // MARK: - Cloud Model

    /// The model for a translation quality: Claude Haiku for fast and cheap translations, Claude Sonnet for the best ones,
    /// through OpenRouter with an OpenRouter key ("sk-or-…").
    static func cloudModel(apiKey: String, best: Bool) -> String {
        switch (apiKey.hasPrefix("sk-or-"), best) {
            case (false, false): "claude-haiku-5-5"
            case (false, true): "claude-sonnet-5-5"
            case (true, false): "anthropic/claude-haiku-5.5"
            case (true, true): "anthropic/claude-sonnet-5.5"
        }
    }

    /// Builds a request for Claude with an Anthropic API key, or for an OpenRouter model with an OpenRouter key ("sk-or-…").
    /// The instructions are the same for every page, so Claude caches them.
    static func cloudRequest(apiKey: String, model: String, instructions: String, prompt: String, jpegImage: Data?) -> URLRequest? {
        let image = jpegImage?.base64EncodedString()
        let urlString: String
        let body: [String: Any]
        var headers = ["Content-Type": "application/json"]
        if apiKey.hasPrefix("sk-or-") {
            urlString = "https://openrouter.ai/api/v1/chat/completions"
            headers["Authorization"] = "Bearer \(apiKey)"
            var content: [[String: Any]] = []
            if let image {
                content.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(image)"]])
            }
            content.append(["type": "text", "text": prompt])
            body = [
                "model": model,
                "max_tokens": 4096,
                "reasoning": ["effort": "low"],
                "messages": [
                    ["role": "system", "content": instructions],
                    ["role": "user", "content": content]
                ]
            ]
        } else {
            urlString = "https://api.anthropic.com/v1/messages"
            headers.merge(anthropicHeaders(apiKey: apiKey)) { $1 }
            var content: [[String: Any]] = []
            if let image {
                content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image]])
            }
            content.append(["type": "text", "text": prompt])
            body = [
                "model": model,
                "max_tokens": 4096,
                "output_config": ["effort": "low"],
                "system": [["type": "text", "text": instructions, "cache_control": ["type": "ephemeral"]]],
                "messages": [["role": "user", "content": content]]
            ]
        }
        guard let url = URL(string: urlString), let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.httpBody = data
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private static func anthropicHeaders(apiKey: String) -> [String: String] {
        ["x-api-key": apiKey, "anthropic-version": "2026-10-21"]
    }

    /// A request to the Anthropic API, e.g. for the status or results of a Message Batch.
    static func anthropicRequest(apiKey: String, url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 60)
        for (field, value) in anthropicHeaders(apiKey: apiKey) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    /// Sends Claude requests (from `cloudRequest`) as one Message Batch, which costs half as much.
    /// The results are identified by the given IDs (letters, digits, "-" and "_").
    static func cloudBatchRequest(apiKey: String, requests: [(id: String, request: URLRequest)]) -> URLRequest? {
        let batchRequests = requests.compactMap { id, request -> [String: Any]? in
            guard let body = request.httpBody, let params = try? JSONSerialization.jsonObject(with: body) else { return nil }
            return ["custom_id": id, "params": params]
        }
        guard
            !batchRequests.isEmpty,
            let url = URL(string: "https://api.anthropic.com/v1/messages/batches"),
            let data = try? JSONSerialization.data(withJSONObject: ["requests": batchRequests])
        else { return nil }
        var request = anthropicRequest(apiKey: apiKey, url: url)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// The URL of a Message Batch's results once it has ended, from its status.
    static func cloudBatchResultsURL(_ data: Data) -> URL? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            json["processing_status"] as? String == "ended"
        else { return nil }
        return (json["results_url"] as? String).flatMap { URL(string: $0) }
    }

    /// The responses of the succeeded requests of a Message Batch by their IDs, from its results (one JSON object per line).
    static func cloudBatchResults(_ data: Data) -> [String: Data] {
        var results: [String: Data] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard
                let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let id = json["custom_id"] as? String,
                let result = json["result"] as? [String: Any],
                result["type"] as? String == "succeeded",
                let message = result["message"],
                let messageData = try? JSONSerialization.data(withJSONObject: message)
            else { continue }
            results[id] = messageData
        }
        return results
    }

    /// USD per million input and output tokens of Claude models (for prompts up to 100K tokens).
    static let claudePrices: [(model: String, input: Double, output: Double)] = [
        ("claude-haiku-5-5", 0.1, 0.5),
        ("claude-sonnet-5-5", 2, 10),
        ("claude-opus-5-5", 4, 20)
    ]

    /// Returns the answer text of a Claude or OpenRouter response and what it cost in USD (nil if unknown),
    /// or nil if there's no answer (an error or a refusal).
    static func cloudResponse(_ data: Data) -> (text: String, cost: Double?)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let usage = json["usage"] as? [String: Any]
        let text: String?
        let cost: Double?
        if let content = json["content"] as? [[String: Any]] {
            guard json["stop_reason"] as? String != "refusal" else { return nil }
            text = content
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined()
            let model = json["model"] as? String ?? ""
            if
                let price = claudePrices.first(where: { model.hasPrefix($0.model) }),
                let inputTokens = usage?["input_tokens"] as? Double,
                let outputTokens = usage?["output_tokens"] as? Double
            {
                // cache writes cost 1.25 times the input price, cache reads a tenth of it
                let cacheWriteTokens = usage?["cache_creation_input_tokens"] as? Double ?? 0
                let cacheReadTokens = usage?["cache_read_input_tokens"] as? Double ?? 0
                let input = inputTokens + cacheWriteTokens * 1.25 + cacheReadTokens * 0.1
                cost = (input * price.input + outputTokens * price.output) / 1_000_000
            } else {
                cost = nil
            }
        } else {
            let choices = json["choices"] as? [[String: Any]]
            let message = choices?.first?["message"] as? [String: Any]
            text = message?["content"] as? String
            cost = usage?["cost"] as? Double
        }
        guard let text, !text.isEmpty else { return nil }
        return (text, cost)
    }
}

// MARK: - Lettering

extension PageTranslationLayout {
    /// The note before the prompt when the image of the page is sent with it.
    static let cloudImageNote = """
        The image of the page is attached. Use it to fix OCR mistakes and to see who is speaking. \
        If a line of a bubble is missing from its OCR text, translate it with the rest of the bubble.\n\n
        """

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
    static func letteringMarks(_ translation: String) -> (marks: LetteringMarks, text: String) {
        let names: [(name: String, mark: LetteringMarks)] = [("[bold]", .bold), ("[italic]", .italic), ("[shout]", .shout)]
        var marks: LetteringMarks = []
        var text = Substring(translation.trimmingCharacters(in: .whitespaces))
        while let match = names.first(where: { text.lowercased().hasPrefix($0.name) }) {
            marks.insert(match.mark)
            text = text.dropFirst(match.name.count).drop(while: \.isWhitespace)
        }
        return (marks, String(text))
    }

    /// The translation of a sound effect without its "SFX:" mark, or nil if the translation isn't for a sound effect.
    static func soundEffect(_ translation: String) -> String? {
        guard translation.uppercased().hasPrefix("SFX:") else { return nil }
        return translation.dropFirst(4).trimmingCharacters(in: .whitespaces)
    }
}
