//
//  CloudTranslation.swift
//  Aidoku
//
//  Created by atakan72 on 12/12/26.
//

import Foundation

/// Translates pages with Claude, through the Anthropic API or OpenRouter.
enum CloudTranslation {
    enum Provider {
        case anthropic
        case openRouter

        /// OpenRouter keys start with "sk-or-".
        init(apiKey: String) {
            self = apiKey.hasPrefix("sk-or-") ? .openRouter : .anthropic
        }

        /// Message Batches cost half as much, but only the Anthropic API has them.
        var hasBatches: Bool {
            self == .anthropic
        }
    }

    enum CloudTranslationError: Error {
        /// The API key is wrong or expired.
        case unauthorized
        /// Too many requests, or the API is overloaded.
        case rateLimited(retryAfter: TimeInterval?)
        /// E.g. the results of a batch that were deleted.
        case notFound
        case failed(statusCode: Int, message: String)
        /// An error or a refusal instead of an answer.
        case noAnswer
    }

    /// What's sent for a page: the instructions are the same for every page, so Claude caches them.
    struct PageRequest {
        var model: String
        var instructions: String
        var prompt: String
        var jpegImage: Data?
    }

    struct Answer: Equatable {
        var text: String
        /// What it cost in USD, nil if unknown.
        var cost: Double?
    }

    private static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let batchesURL = URL(string: "https://api.anthropic.com/v1/messages/batches")!
    private static let openRouterURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let anthropicVersion = "2026-10-21"
    private static let maxTokens = 4096

    /// USD per million input and output tokens of a Claude model (for prompts up to 100K tokens).
    struct Price {
        var model: String
        var input: Double
        var output: Double
    }

    static let prices = [
        Price(model: "claude-haiku-5-5", input: 0.1, output: 0.5),
        Price(model: "claude-sonnet-5-5", input: 2, output: 10),
        Price(model: "claude-opus-5-5", input: 4, output: 20)
    ]

    /// The current month as stored with the monthly cost ("2026-12").
    static var currentMonth: String {
        let components = Calendar.current.dateComponents([.year, .month], from: Date())
        return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
    }

    /// Claude Haiku for fast and cheap translations, Claude Sonnet for the best ones.
    static func model(apiKey: String, quality: ReaderSettings.TranslationQuality) -> String {
        switch (Provider(apiKey: apiKey), quality) {
            case (.anthropic, .fast): "claude-haiku-5-5"
            case (.anthropic, .best): "claude-sonnet-5-5"
            case (.openRouter, .fast): "anthropic/claude-haiku-5.5"
            case (.openRouter, .best): "anthropic/claude-sonnet-5.5"
        }
    }

    /// Translates a page, off the main actor as the request holds the page image.
    @concurrent
    static func translate(_ page: PageRequest, apiKey: String) async throws -> Answer {
        let data = try await send(request(page, apiKey: apiKey))
        guard let answer = answer(data) else { throw CloudTranslationError.noAnswer }
        return answer
    }

    /// Sends pages as one Message Batch, which is usually done within an hour, and returns its ID.
    /// The answers are identified by the IDs of the pages (letters, digits, "-" and "_").
    @concurrent
    static func submitBatch(_ pages: [(id: String, page: PageRequest)], apiKey: String) async throws -> String {
        let data = try await send(batchRequest(pages, apiKey: apiKey))
        return try decoder.decode(BatchStatus.self, from: data).id
    }

    /// The answers of a Message Batch by the IDs of its pages, or nil if it hasn't ended yet.
    @concurrent
    static func batchAnswers(id: String, apiKey: String) async throws -> [String: Answer]? {
        let status = try await send(anthropicRequest(apiKey: apiKey, url: batchesURL.appendingPathComponent(id)))
        guard let resultsURL = resultsURL(status) else { return nil }
        return batchAnswers(try await send(anthropicRequest(apiKey: apiKey, url: resultsURL)))
    }

    /// Asks to stop a Message Batch: pages it hasn't translated yet aren't paid for, the others are still in its answers.
    @concurrent
    static func cancelBatch(id: String, apiKey: String) async throws {
        var request = anthropicRequest(apiKey: apiKey, url: batchesURL.appendingPathComponent(id).appendingPathComponent("cancel"))
        request.httpMethod = "POST"
        _ = try await send(request)
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, urlResponse) = try await URLSession.shared.data(for: request)
        let response = urlResponse as? HTTPURLResponse
        switch response?.statusCode {
            case 200:
                return data
            case 401, 403:
                throw CloudTranslationError.unauthorized
            case 404:
                throw CloudTranslationError.notFound
            case 429, 529:
                let retryAfter = response?.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
                throw CloudTranslationError.rateLimited(retryAfter: retryAfter)
            default:
                throw CloudTranslationError.failed(
                    statusCode: response?.statusCode ?? 0,
                    message: String(bytes: data.prefix(300), encoding: .utf8) ?? ""
                )
        }
    }
}

// MARK: - Requests

extension CloudTranslation {
    private static let encoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    private struct AnthropicMessages: Encodable {
        struct Text: Encodable {
            struct CacheControl: Encodable {
                var type = "ephemeral"
            }

            var type = "text"
            var text: String
            var cacheControl: CacheControl?
        }

        struct Content: Encodable {
            struct Source: Encodable {
                var type = "base64"
                var mediaType = "image/jpeg"
                var data: String
            }

            var type: String
            var text: String?
            var source: Source?
        }

        struct Message: Encodable {
            var role = "user"
            var content: [Content]
        }

        struct OutputConfig: Encodable {
            var effort = "low"
        }

        var model: String
        var maxTokens = CloudTranslation.maxTokens
        var outputConfig = OutputConfig()
        var system: [Text]
        var messages: [Message]

        init(_ page: PageRequest) {
            model = page.model
            system = [.init(text: page.instructions, cacheControl: .init())]
            var content: [Content] = []
            if let image = page.jpegImage {
                content.append(.init(type: "image", source: .init(data: image.base64EncodedString())))
            }
            content.append(.init(type: "text", text: page.prompt))
            messages = [.init(content: content)]
        }
    }

    private struct OpenRouterCompletion: Encodable {
        struct Content: Encodable {
            struct ImageURL: Encodable {
                var url: String
            }

            var type: String
            var text: String?
            var imageUrl: ImageURL?
        }

        struct Message: Encodable {
            var role: String
            var content: [Content]
        }

        struct SystemMessage: Encodable {
            var role = "system"
            var content: String
        }

        struct Reasoning: Encodable {
            var effort = "low"
        }

        var model: String
        var maxTokens = CloudTranslation.maxTokens
        var reasoning = Reasoning()
        var messages: [Message]
        var system: SystemMessage

        init(_ page: PageRequest) {
            model = page.model
            system = .init(content: page.instructions)
            var content: [Content] = []
            if let image = page.jpegImage {
                content.append(.init(type: "image_url", imageUrl: .init(url: "data:image/jpeg;base64,\(image.base64EncodedString())")))
            }
            content.append(.init(type: "text", text: page.prompt))
            messages = [.init(role: "user", content: content)]
        }

        func encode(to encoder: Encoder) throws {
            // the system message comes first in the messages
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(model, forKey: .model)
            try container.encode(maxTokens, forKey: .maxTokens)
            try container.encode(reasoning, forKey: .reasoning)
            var messagesContainer = container.nestedUnkeyedContainer(forKey: .messages)
            try messagesContainer.encode(system)
            for message in messages {
                try messagesContainer.encode(message)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case model
            case maxTokens
            case reasoning
            case messages
        }
    }

    private struct BatchRequest: Encodable {
        struct Item: Encodable {
            var customId: String
            var params: AnthropicMessages
        }

        var requests: [Item]
    }

    /// The request for a page, to Claude with an Anthropic API key, or else to OpenRouter.
    static func request(_ page: PageRequest, apiKey: String) throws -> URLRequest {
        switch Provider(apiKey: apiKey) {
            case .anthropic:
                var request = anthropicRequest(apiKey: apiKey, url: messagesURL)
                request.httpMethod = "POST"
                request.httpBody = try encoder.encode(AnthropicMessages(page))
                return request
            case .openRouter:
                var request = URLRequest(url: openRouterURL, timeoutInterval: 60)
                request.httpMethod = "POST"
                request.httpBody = try encoder.encode(OpenRouterCompletion(page))
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                return request
        }
    }

    static func batchRequest(_ pages: [(id: String, page: PageRequest)], apiKey: String) throws -> URLRequest {
        var request = anthropicRequest(apiKey: apiKey, url: batchesURL)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.httpBody = try encoder.encode(BatchRequest(requests: pages.map { .init(customId: $0.id, params: .init($0.page)) }))
        return request
    }

    private static func anthropicRequest(apiKey: String, url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        return request
    }
}

// MARK: - Responses

extension CloudTranslation {
    private static let decoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private struct AnthropicMessage: Decodable {
        struct Content: Decodable {
            var type: String
            var text: String?
        }

        struct Usage: Decodable {
            var inputTokens: Double
            var outputTokens: Double
            var cacheCreationInputTokens: Double?
            var cacheReadInputTokens: Double?
        }

        var model: String?
        var content: [Content]
        var stopReason: String?
        var usage: Usage?

        var answer: Answer? {
            guard stopReason != "refusal" else { return nil }
            let text = content.filter { $0.type == "text" }.compactMap(\.text).joined()
            guard !text.isEmpty else { return nil }
            var cost: Double?
            if let usage, let model, let price = CloudTranslation.prices.first(where: { model.hasPrefix($0.model) }) {
                // cache writes cost 1.25 times the input price, cache reads a tenth of it
                let input = usage.inputTokens + (usage.cacheCreationInputTokens ?? 0) * 1.25 + (usage.cacheReadInputTokens ?? 0) * 0.1
                cost = (input * price.input + usage.outputTokens * price.output) / 1_000_000
            }
            return Answer(text: text, cost: cost)
        }
    }

    private struct OpenRouterResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                var content: String?
            }

            var message: Message
        }

        struct Usage: Decodable {
            var cost: Double?
        }

        var choices: [Choice]
        var usage: Usage?

        var answer: Answer? {
            guard let text = choices.first?.message.content, !text.isEmpty else { return nil }
            return Answer(text: text, cost: usage?.cost)
        }
    }

    private struct BatchStatus: Decodable {
        var id: String
        var processingStatus: String
        var resultsUrl: URL?
    }

    private struct BatchResult: Decodable {
        struct Result: Decodable {
            var type: String
            var message: AnthropicMessage?
        }

        var customId: String
        var result: Result
    }

    /// The answer of a Claude or OpenRouter response, or nil if there's none (an error or a refusal).
    static func answer(_ data: Data) -> Answer? {
        if let message = try? decoder.decode(AnthropicMessage.self, from: data) {
            message.answer
        } else {
            (try? decoder.decode(OpenRouterResponse.self, from: data))?.answer
        }
    }

    /// The answers of the succeeded requests of a Message Batch by their IDs, from its results (one JSON object per line).
    static func batchAnswers(_ data: Data) -> [String: Answer] {
        var answers: [String: Answer] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard
                let result = try? decoder.decode(BatchResult.self, from: Data(line)),
                result.result.type == "succeeded",
                let answer = result.result.message?.answer
            else { continue }
            answers[result.customId] = answer
        }
        return answers
    }

    /// The URL of a Message Batch's results from its status, once it has ended.
    static func resultsURL(_ status: Data) -> URL? {
        guard let status = try? decoder.decode(BatchStatus.self, from: status), status.processingStatus == "ended" else { return nil }
        return status.resultsUrl
    }
}
