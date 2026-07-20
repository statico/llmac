import Foundation

// Wire types for the subset of the OpenAI API that `llmac serve` speaks. Field names follow
// OpenAI's snake_case exactly so off-the-shelf clients work unmodified.

// MARK: - Requests

/// One message in a chat completion request.
///
/// `content` is decoded leniently: OpenAI clients send either a plain string or an array of
/// content parts (`[{"type": "text", "text": "..."}]`). Non-text parts are dropped — the model
/// cannot see images before macOS 27.
struct ChatMessage: Codable, Equatable {
    var role: String
    var content: String

    init(role: String, content: String) {
        self.role = role
        self.content = content
    }

    private enum CodingKeys: String, CodingKey {
        case role, content
    }

    private struct ContentPart: Decodable {
        var type: String?
        var text: String?
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(String.self, forKey: .role)
        if let text = try? container.decode(String.self, forKey: .content) {
            content = text
        } else if let parts = try? container.decode([ContentPart].self, forKey: .content) {
            content = parts.compactMap { $0.text }.joined()
        } else {
            content = ""
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
    }
}

struct ChatCompletionRequest: Decodable {
    var model: String?
    var messages: [ChatMessage]
    var stream: Bool?
    var temperature: Double?
    var maxTokens: Int?
    var maxCompletionTokens: Int?

    /// `max_completion_tokens` is the current spelling; `max_tokens` is the legacy one. Prefer
    /// whichever the client actually sent.
    var effectiveMaxTokens: Int? { maxCompletionTokens ?? maxTokens }

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, temperature
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
    }
}

// MARK: - Responses

struct ModelObject: Encodable {
    var id: String
    var object = "model"
    var created: Int
    var ownedBy = "apple"

    enum CodingKeys: String, CodingKey {
        case id, object, created
        case ownedBy = "owned_by"
    }
}

struct ModelList: Encodable {
    var object = "list"
    var data: [ModelObject]
}

struct ChatCompletionResponse: Encodable {
    struct Choice: Encodable {
        var index: Int
        var message: ChatMessage
        var finishReason: String?

        enum CodingKeys: String, CodingKey {
            case index, message
            case finishReason = "finish_reason"
        }
    }

    struct Usage: Encodable {
        var promptTokens: Int
        var completionTokens: Int
        var totalTokens: Int

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case totalTokens = "total_tokens"
        }
    }

    var id: String
    var object = "chat.completion"
    var created: Int
    var model: String
    var choices: [Choice]
    var usage: Usage?
}

struct ChatCompletionChunk: Encodable {
    struct Delta: Encodable {
        var role: String?
        var content: String?
    }

    struct Choice: Encodable {
        var index: Int
        var delta: Delta
        var finishReason: String?

        enum CodingKeys: String, CodingKey {
            case index, delta
            case finishReason = "finish_reason"
        }
    }

    var id: String
    var object = "chat.completion.chunk"
    var created: Int
    var model: String
    var choices: [Choice]
}

/// OpenAI's error envelope. Clients look for `error.message`, so every failure path uses it.
struct OpenAIErrorResponse: Encodable {
    struct Body: Encodable {
        var message: String
        var type: String
        var param: String?
        var code: String?
    }

    var error: Body

    init(message: String, type: String = "invalid_request_error", param: String? = nil, code: String? = nil) {
        error = Body(message: message, type: type, param: param, code: code)
    }
}

// MARK: - Coding

enum OpenAIJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        // Stable key order keeps SSE payloads diffable and tests deterministic. Never enable
        // pretty printing: an SSE `data:` frame must not contain raw newlines.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static let decoder = JSONDecoder()

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    static func string<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encode(value), as: UTF8.self)
    }

    /// An OpenAI-shaped error as a ready-to-send HTTP response.
    static func errorResponse(status: Int, message: String, type: String = "invalid_request_error", param: String? = nil, code: String? = nil) -> HTTPResponse {
        let payload = OpenAIErrorResponse(message: message, type: type, param: param, code: code)
        let body = (try? encode(payload)) ?? Data("{\"error\":{\"message\":\"internal error\"}}".utf8)
        return .json(status: status, body: body)
    }
}

/// A very rough token estimate for the `usage` block. The framework exposes no token counter, so
/// this is the conventional ~4-characters-per-token heuristic — reported so clients that require
/// the field keep working, not as an accurate accounting.
enum TokenEstimate {
    static func count(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.count + 3) / 4)
    }
}
