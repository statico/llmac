import Foundation
import FoundationModels

// The OpenAI-compatible surface: `GET /v1/models` and `POST /v1/chat/completions`, streaming and
// buffered. The routing and request→session mapping are kept free of any live model call so they
// can be tested without Apple Intelligence; `FoundationModelsEngine` is the only piece that
// actually talks to the framework.

// MARK: - Errors

enum ServerError: Error, Equatable {
    case badRequest(String, param: String? = nil)
}

// MARK: - Message mapping

enum ChatMapping {
    /// A chat request reduced to what a `LanguageModelSession` needs.
    struct Plan: Sendable, Equatable {
        /// Concatenated `system`/`developer` messages, mapped to session instructions.
        var instructions: String?
        /// Earlier user/assistant turns, replayed into the session transcript so multi-turn works.
        var history: [ChatMessage]
        /// The final user message, the one actually generated against.
        var prompt: String
    }

    static func plan(_ messages: [ChatMessage]) throws -> Plan {
        guard !messages.isEmpty else {
            throw ServerError.badRequest("'messages' must not be empty", param: "messages")
        }

        var systemParts: [String] = []
        var turns: [ChatMessage] = []

        for message in messages {
            switch message.role {
            case "system", "developer":
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { systemParts.append(text) }
            case "user", "assistant":
                turns.append(message)
            case "tool", "function":
                throw ServerError.badRequest(
                    "tool messages are not supported: llmac does not implement tool calling",
                    param: "messages")
            default:
                throw ServerError.badRequest(
                    "unsupported message role '\(message.role)'", param: "messages")
            }
        }

        // The framework generates from a prompt, so the conversation must end on a user turn.
        // Assistant prefill (a trailing assistant message) has no equivalent here.
        guard let last = turns.last, last.role == "user" else {
            throw ServerError.badRequest(
                "the last message must have role 'user'", param: "messages")
        }

        return Plan(
            instructions: systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n"),
            history: Array(turns.dropLast()),
            prompt: last.content)
    }
}

// MARK: - Engine

/// Everything the router needs from the model. A protocol so the routing, JSON, and SSE framing
/// can be exercised in tests without Apple Intelligence.
protocol ChatEngine: Sendable {
    func complete(
        modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?
    ) async throws -> String

    func stream(
        modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?,
        onDelta: @Sendable (String) async throws -> Void
    ) async throws
}

/// The real engine, backed by `LanguageModelSession`.
struct FoundationModelsEngine: ChatEngine {

    func complete(
        modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?
    ) async throws -> String {
        let session = try Self.makeSession(modelName: modelName, plan: plan)
        let options = Self.options(temperature: temperature, maxTokens: maxTokens)
        return try await session.respond(to: plan.prompt, options: options).content
    }

    func stream(
        modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?,
        onDelta: @Sendable (String) async throws -> Void
    ) async throws {
        let session = try Self.makeSession(modelName: modelName, plan: plan)
        let options = Self.options(temperature: temperature, maxTokens: maxTokens)

        // Snapshots are cumulative, so every tick must be diffed against the last before it can
        // become an OpenAI `delta`.
        var differ = SnapshotDiffer()
        for try await snapshot in session.streamResponse(to: plan.prompt, options: options) {
            let delta = differ.delta(for: snapshot.content)
            if !delta.isEmpty { try await onDelta(delta) }
        }
    }

    private static func options(temperature: Double?, maxTokens: Int?) -> GenerationOptions {
        GenerationOptions(temperature: temperature, maximumResponseTokens: maxTokens)
    }

    /// Rebuilds the OpenAI conversation as a session.
    ///
    /// Prior turns go in as transcript entries rather than being re-generated: replaying them
    /// through `respond` would burn the context window and take seconds per turn.
    private static func makeSession(modelName: String, plan: ChatMapping.Plan) throws
        -> LanguageModelSession
    {
        let model = try ModelCatalog.model(named: modelName)

        let session: LanguageModelSession
        if plan.history.isEmpty {
            session = LanguageModelSession(model: model, instructions: plan.instructions)
        } else {
            var entries: [Transcript.Entry] = []
            if let instructions = plan.instructions {
                entries.append(
                    .instructions(
                        Transcript.Instructions(
                            segments: [.text(Transcript.TextSegment(content: instructions))],
                            toolDefinitions: [])))
            }
            for message in plan.history {
                let segment = Transcript.Segment.text(
                    Transcript.TextSegment(content: message.content))
                if message.role == "assistant" {
                    entries.append(
                        .response(Transcript.Response(assetIDs: [], segments: [segment])))
                } else {
                    entries.append(.prompt(Transcript.Prompt(segments: [segment])))
                }
            }
            session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
        }

        // ~4ms, and it cuts time-to-first-token from roughly 1.0s to 0.35s.
        session.prewarm()
        return session
    }
}

// MARK: - Router

/// Maps HTTP requests onto the engine and back into OpenAI-shaped JSON.
struct Router: Sendable {
    let defaultModel: String
    let engine: any ChatEngine
    /// Injectable so tests get deterministic ids and timestamps.
    var now: @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }
    var makeID: @Sendable () -> String = { "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// A stable `created` for the model list: these are built-in configurations, not uploads, so
    /// a moving timestamp would just make responses non-reproducible.
    static let modelsCreated = 1_750_000_000

    func handle(_ request: HTTPRequest, _ writer: any HTTPResponseWriter) async {
        do {
            if request.method == "OPTIONS" {
                try await writer.send(HTTPResponse(status: 200, headers: Self.corsHeaders))
                return
            }

            switch (request.method, request.path) {
            case ("GET", "/v1/models"), ("GET", "/models"):
                try await writer.send(Self.decorate(modelsResponse()))

            case ("GET", "/health"), ("GET", "/"):
                try await writer.send(
                    Self.decorate(.json(status: 200, body: Data("{\"status\":\"ok\"}".utf8))))

            case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
                try await handleChatCompletions(request, writer)

            case (_, "/v1/models"), (_, "/v1/chat/completions"):
                try await writer.send(
                    Self.decorate(
                        OpenAIJSON.errorResponse(
                            status: 405, message: "method \(request.method) not allowed",
                            type: "invalid_request_error")))

            default:
                if request.method == "GET", request.path.hasPrefix("/v1/models/") {
                    try await handleSingleModel(
                        String(request.path.dropFirst("/v1/models/".count)), writer)
                } else {
                    try await writer.send(
                        Self.decorate(
                            OpenAIJSON.errorResponse(
                                status: 404, message: "unknown route \(request.path)",
                                type: "invalid_request_error")))
                }
            }
        } catch {
            // The socket went away, or encoding failed. Nothing left to say to this client.
            try? await writer.send(
                OpenAIJSON.errorResponse(status: 500, message: LlmacError.describe(error), type: "server_error"))
        }
    }

    // MARK: Models

    private func modelsResponse() -> HTTPResponse {
        let list = ModelList(
            data: ModelCatalog.entries.map {
                ModelObject(id: $0.name, created: Self.modelsCreated)
            })
        guard let body = try? OpenAIJSON.encode(list) else {
            return OpenAIJSON.errorResponse(status: 500, message: "could not encode model list", type: "server_error")
        }
        return .json(status: 200, body: body)
    }

    private func handleSingleModel(_ name: String, _ writer: any HTTPResponseWriter) async throws {
        guard ModelCatalog.entries.contains(where: { $0.name == name }) else {
            try await writer.send(Self.decorate(Self.unknownModelResponse(name)))
            return
        }
        let body = try OpenAIJSON.encode(ModelObject(id: name, created: Self.modelsCreated))
        try await writer.send(Self.decorate(.json(status: 200, body: body)))
    }

    static func unknownModelResponse(_ name: String) -> HTTPResponse {
        let available = ModelCatalog.entries.map(\.name).joined(separator: ", ")
        return OpenAIJSON.errorResponse(
            status: 400,
            message: "unknown model '\(name)'. available models: \(available)",
            type: "invalid_request_error",
            param: "model",
            code: "model_not_found")
    }

    // MARK: Chat completions

    private func handleChatCompletions(_ request: HTTPRequest, _ writer: any HTTPResponseWriter)
        async throws
    {
        let parsed: ChatCompletionRequest
        do {
            parsed = try OpenAIJSON.decoder.decode(ChatCompletionRequest.self, from: request.body)
        } catch {
            try await writer.send(
                Self.decorate(
                    OpenAIJSON.errorResponse(
                        status: 400, message: "could not parse request body as JSON: \(error)")))
            return
        }

        let modelName = parsed.model?.isEmpty == false ? parsed.model! : defaultModel
        guard ModelCatalog.entries.contains(where: { $0.name == modelName }) else {
            try await writer.send(Self.decorate(Self.unknownModelResponse(modelName)))
            return
        }

        let plan: ChatMapping.Plan
        do {
            plan = try ChatMapping.plan(parsed.messages)
        } catch let ServerError.badRequest(message, param) {
            try await writer.send(
                Self.decorate(
                    OpenAIJSON.errorResponse(status: 400, message: message, param: param)))
            return
        }

        if parsed.stream == true {
            try await streamCompletion(parsed, plan: plan, modelName: modelName, writer: writer)
        } else {
            try await bufferedCompletion(parsed, plan: plan, modelName: modelName, writer: writer)
        }
    }

    private func bufferedCompletion(
        _ parsed: ChatCompletionRequest, plan: ChatMapping.Plan, modelName: String,
        writer: any HTTPResponseWriter
    ) async throws {
        let text: String
        do {
            text = try await engine.complete(
                modelName: modelName, plan: plan, temperature: parsed.temperature,
                maxTokens: parsed.effectiveMaxTokens)
        } catch {
            try await writer.send(Self.decorate(Self.errorResponse(for: error)))
            return
        }

        let promptText =
            (plan.instructions ?? "") + plan.history.map(\.content).joined() + plan.prompt
        let response = ChatCompletionResponse(
            id: makeID(),
            created: now(),
            model: modelName,
            choices: [
                .init(
                    index: 0, message: ChatMessage(role: "assistant", content: text),
                    finishReason: "stop")
            ],
            usage: .init(
                promptTokens: TokenEstimate.count(promptText),
                completionTokens: TokenEstimate.count(text),
                totalTokens: TokenEstimate.count(promptText) + TokenEstimate.count(text)))

        try await writer.send(Self.decorate(.json(status: 200, body: try OpenAIJSON.encode(response))))
    }

    private func streamCompletion(
        _ parsed: ChatCompletionRequest, plan: ChatMapping.Plan, modelName: String,
        writer: any HTTPResponseWriter
    ) async throws {
        let id = makeID()
        let created = now()

        @Sendable func chunk(
            role: String? = nil, content: String? = nil, finishReason: String? = nil
        ) -> ChatCompletionChunk {
            ChatCompletionChunk(
                id: id, created: created, model: modelName,
                choices: [
                    .init(
                        index: 0, delta: .init(role: role, content: content),
                        finishReason: finishReason)
                ])
        }

        try await writer.beginStream(status: 200, headers: SSE.headers + Self.corsHeaders)

        // OpenAI's first chunk carries the role and no content.
        try await writer.writeStream(SSE.event(try OpenAIJSON.string(chunk(role: "assistant"))))

        do {
            try await engine.stream(
                modelName: modelName, plan: plan, temperature: parsed.temperature,
                maxTokens: parsed.effectiveMaxTokens
            ) { delta in
                try await writer.writeStream(SSE.event(try OpenAIJSON.string(chunk(content: delta))))
            }
        } catch {
            // Headers are long gone, so the only way to report this is inside the stream.
            let payload = Self.openAIError(for: error).payload
            try? await writer.writeStream(SSE.event(try OpenAIJSON.string(payload)))
            try? await writer.writeStream(SSE.done)
            try await writer.endStream()
            return
        }

        try await writer.writeStream(
            SSE.event(try OpenAIJSON.string(chunk(content: "", finishReason: "stop"))))
        try await writer.writeStream(SSE.done)
        try await writer.endStream()
    }

    // MARK: Error mapping

    /// Classifies a generation failure once. Both reply paths go through this, so a streamed
    /// error and a buffered one say exactly the same thing — `LlmacError.describe` is deliberately
    /// not used here, because its guidance is phrased for the CLI ("drop --continue") and makes no
    /// sense to an HTTP client.
    ///
    /// A blown context window is the client's problem (too much conversation), so it is a 400,
    /// not a 500 — and it must never take the server down.
    static func openAIError(for error: Error) -> (status: Int, payload: OpenAIErrorResponse) {
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize:
                return (
                    400,
                    OpenAIErrorResponse(
                        message:
                            "conversation exceeds the 4096-token context window (input plus output). Send fewer or shorter messages.",
                        type: "invalid_request_error", param: "messages",
                        code: "context_length_exceeded")
                )
            case .guardrailViolation:
                return (
                    400,
                    OpenAIErrorResponse(
                        message:
                            "blocked by the model's safety guardrails. Try model 'default-permissive'.",
                        type: "invalid_request_error", code: "content_filter")
                )
            case .rateLimited:
                return (
                    503,
                    OpenAIErrorResponse(
                        message: "the model is rate limited. Try again shortly.",
                        type: "server_error", code: "rate_limited")
                )
            default:
                return (
                    500,
                    OpenAIErrorResponse(
                        message: "generation failed: \(error.localizedDescription)",
                        type: "server_error")
                )
            }
        }
        if case LlmacError.unknownModel(let name, _) = error {
            let available = ModelCatalog.entries.map(\.name).joined(separator: ", ")
            return (
                400,
                OpenAIErrorResponse(
                    message: "unknown model '\(name)'. available models: \(available)",
                    type: "invalid_request_error", param: "model", code: "model_not_found")
            )
        }
        return (
            500,
            OpenAIErrorResponse(message: LlmacError.describe(error), type: "server_error")
        )
    }

    static func errorResponse(for error: Error) -> HTTPResponse {
        let (status, payload) = openAIError(for: error)
        guard let body = try? OpenAIJSON.encode(payload) else {
            return OpenAIJSON.errorResponse(status: 500, message: "internal error", type: "server_error")
        }
        return .json(status: status, body: body)
    }

    // MARK: CORS

    /// Browser-based OpenAI clients pointed at localhost are a normal way to use this, and they
    /// fail without these.
    static let corsHeaders: [(name: String, value: String)] = [
        ("Access-Control-Allow-Origin", "*"),
        ("Access-Control-Allow-Headers", "Content-Type, Authorization"),
        ("Access-Control-Allow-Methods", "GET, POST, OPTIONS"),
    ]

    private static func decorate(_ response: HTTPResponse) -> HTTPResponse {
        var response = response
        response.headers.append(contentsOf: corsHeaders)
        return response
    }
}

// MARK: - Server

/// The `serve` subcommand's entry point: an OpenAI-compatible HTTP server over the on-device model.
struct Server {
    let host: String
    let port: UInt16
    let defaultModel: String

    init(host: String, port: UInt16, defaultModel: String) {
        self.host = host
        self.port = port
        self.defaultModel = defaultModel
    }

    /// Blocks, serving requests, until the surrounding task is cancelled.
    func run() async throws {
        // Fail fast and loudly: a server that accepts connections only to 500 on every request is
        // worse than one that refuses to start.
        let model = try ModelCatalog.model(named: defaultModel)
        try LlmacError.checkAvailability(model)

        let router = Router(defaultModel: defaultModel, engine: FoundationModelsEngine())
        let server = HTTPServer(host: host, port: port) { request, writer in
            await router.handle(request, writer)
        }

        try await server.run { port in
            FileHandle.standardError.write(
                Data(
                    "llmac serving http://\(self.host):\(port)/v1 (model: \(self.defaultModel))\n"
                        .utf8))
        }
    }
}
