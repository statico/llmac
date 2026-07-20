import Foundation
import Testing

@testable import llmac

// These tests never touch Apple Intelligence and never make a model call: the engine is faked.
// What is under test is the part that is easy to get wrong and cheap to check — HTTP framing,
// JSON shape, and routing decisions.

// MARK: - Fakes

/// A `ChatEngine` that replays canned text (or throws) instead of calling the model.
struct FakeEngine: ChatEngine {
    var reply: String = "hello"
    /// Deltas handed to the streaming callback, in order.
    var deltas: [String] = ["he", "llo"]
    var error: (any Error)?
    /// Captures what the router passed down, for assertions.
    let seen = Box()

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _plan: ChatMapping.Plan?
        private var _model: String?
        private var _temperature: Double?
        private var _maxTokens: Int?

        var plan: ChatMapping.Plan? { lock.withLock { _plan } }
        var model: String? { lock.withLock { _model } }
        var temperature: Double? { lock.withLock { _temperature } }
        var maxTokens: Int? { lock.withLock { _maxTokens } }

        func record(_ plan: ChatMapping.Plan, _ model: String, _ temperature: Double?, _ maxTokens: Int?) {
            lock.withLock {
                _plan = plan
                _model = model
                _temperature = temperature
                _maxTokens = maxTokens
            }
        }
    }

    func complete(modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?)
        async throws -> String
    {
        seen.record(plan, modelName, temperature, maxTokens)
        if let error { throw error }
        return reply
    }

    func stream(
        modelName: String, plan: ChatMapping.Plan, temperature: Double?, maxTokens: Int?,
        onDelta: @Sendable (String) async throws -> Void
    ) async throws {
        seen.record(plan, modelName, temperature, maxTokens)
        if let error { throw error }
        for delta in deltas { try await onDelta(delta) }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

/// A router with fixed id/timestamp so responses are byte-comparable.
private func makeRouter(_ engine: any ChatEngine = FakeEngine()) -> Router {
    Router(
        defaultModel: "default", engine: engine, now: { 1_700_000_000 },
        makeID: { "chatcmpl-test" })
}

private func request(
    _ method: String, _ path: String, body: String = "", headers: [(String, String)] = []
) -> HTTPRequest {
    var all: [(name: String, value: String)] = headers.map { ($0.0.lowercased(), $0.1) }
    all.append(("content-length", "\(body.utf8.count)"))
    return HTTPRequest(
        method: method, path: path, query: "", version: "HTTP/1.1", headers: all,
        body: Data(body.utf8))
}

private func json(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

// MARK: - HTTP parsing

@Suite("HTTPRequestParser")
struct HTTPRequestParserTests {

    @Test("parses a request line, headers, and body in one pass")
    func simpleRequest() throws {
        var parser = HTTPRequestParser()
        parser.append(
            Data(
                "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}"
                    .utf8))

        let request = try #require(try parser.nextRequest())
        #expect(request.method == "POST")
        #expect(request.path == "/v1/chat/completions")
        #expect(request.version == "HTTP/1.1")
        #expect(request.header("content-type") == "application/json")
        #expect(String(decoding: request.body, as: UTF8.self) == "{\"a\":1}")
        #expect(try parser.nextRequest() == nil)
    }

    @Test("header lookup is case-insensitive")
    func headerCasing() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("GET / HTTP/1.1\r\nX-Weird-Case: yes\r\n\r\n".utf8))
        let request = try #require(try parser.nextRequest())
        #expect(request.header("X-WEIRD-CASE") == "yes")
        #expect(request.header("x-weird-case") == "yes")
    }

    @Test("strips the query string from the path")
    func queryString() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("GET /v1/models?limit=2 HTTP/1.1\r\n\r\n".utf8))
        let request = try #require(try parser.nextRequest())
        #expect(request.path == "/v1/models")
        #expect(request.query == "limit=2")
    }

    /// The classic bug: a body split across several `NWConnection.receive` callbacks.
    @Test("waits for a body that arrives in pieces")
    func splitBody() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("POST /x HTTP/1.1\r\nContent-Length: 12\r\n\r\nHel".utf8))
        #expect(try parser.nextRequest() == nil)
        parser.append(Data("lo, ".utf8))
        #expect(try parser.nextRequest() == nil)
        parser.append(Data("wor".utf8))
        #expect(try parser.nextRequest() == nil)
        parser.append(Data("ld".utf8))

        let request = try #require(try parser.nextRequest())
        #expect(String(decoding: request.body, as: UTF8.self) == "Hello, world")
    }

    @Test("waits when even the header block is incomplete")
    func splitHeaders() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("POST /x HTT".utf8))
        #expect(try parser.nextRequest() == nil)
        parser.append(Data("P/1.1\r\nContent-Le".utf8))
        #expect(try parser.nextRequest() == nil)
        parser.append(Data("ngth: 2\r\n\r\nhi".utf8))
        let request = try #require(try parser.nextRequest())
        #expect(String(decoding: request.body, as: UTF8.self) == "hi")
    }

    @Test("a body byte must not leak into the next request")
    func exactBodyBoundary() throws {
        var parser = HTTPRequestParser()
        parser.append(
            Data("POST /a HTTP/1.1\r\nContent-Length: 5\r\n\r\nabcdeGET /b HTTP/1.1\r\n\r\n".utf8))

        let first = try #require(try parser.nextRequest())
        #expect(String(decoding: first.body, as: UTF8.self) == "abcde")
        let second = try #require(try parser.nextRequest())
        #expect(second.method == "GET")
        #expect(second.path == "/b")
        #expect(second.body.isEmpty)
    }

    @Test("handles several pipelined requests in one buffer")
    func pipelining() throws {
        var parser = HTTPRequestParser()
        parser.append(
            Data("GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\nGET /c HTTP/1.1\r\n\r\n".utf8))
        var paths: [String] = []
        while let request = try parser.nextRequest() { paths.append(request.path) }
        #expect(paths == ["/a", "/b", "/c"])
    }

    @Test("tolerates bare LF line endings")
    func bareLF() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("GET /a HTTP/1.1\nHost: x\n\n".utf8))
        let request = try #require(try parser.nextRequest())
        #expect(request.path == "/a")
        #expect(request.header("host") == "x")
    }

    @Test("a body with no Content-Length is treated as empty")
    func noContentLength() throws {
        var parser = HTTPRequestParser()
        parser.append(Data("GET /a HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        let request = try #require(try parser.nextRequest())
        #expect(request.body.isEmpty)
    }

    @Test("rejects a malformed request line")
    func malformedRequestLine() {
        var parser = HTTPRequestParser()
        parser.append(Data("GARBAGE\r\n\r\n".utf8))
        #expect(throws: HTTPParseError.self) { try parser.nextRequest() }
    }

    @Test("rejects a non-numeric Content-Length")
    func badContentLength() {
        var parser = HTTPRequestParser()
        parser.append(Data("POST /a HTTP/1.1\r\nContent-Length: banana\r\n\r\n".utf8))
        #expect(throws: HTTPParseError.self) { try parser.nextRequest() }
    }

    @Test("rejects chunked request bodies rather than mis-parsing them")
    func chunkedRequest() {
        var parser = HTTPRequestParser()
        parser.append(Data("POST /a HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8))
        #expect(throws: HTTPParseError.self) { try parser.nextRequest() }
    }
}

@Suite("keep-alive")
struct KeepAliveTests {

    private func parse(_ raw: String) throws -> HTTPRequest {
        var parser = HTTPRequestParser()
        parser.append(Data(raw.utf8))
        return try #require(try parser.nextRequest())
    }

    @Test("HTTP/1.1 defaults to persistent")
    func http11Default() throws {
        #expect(try parse("GET / HTTP/1.1\r\n\r\n").wantsKeepAlive)
    }

    @Test("HTTP/1.1 honours Connection: close")
    func http11Close() throws {
        #expect(try !parse("GET / HTTP/1.1\r\nConnection: close\r\n\r\n").wantsKeepAlive)
    }

    @Test("Connection header value casing does not matter")
    func closeCasing() throws {
        #expect(try !parse("GET / HTTP/1.1\r\nConnection: Close\r\n\r\n").wantsKeepAlive)
    }

    @Test("HTTP/1.0 defaults to closing")
    func http10Default() throws {
        #expect(try !parse("GET / HTTP/1.0\r\n\r\n").wantsKeepAlive)
    }

    @Test("HTTP/1.0 honours Connection: keep-alive")
    func http10KeepAlive() throws {
        #expect(try parse("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n").wantsKeepAlive)
    }
}

@Suite("response framing")
struct ResponseFramingTests {

    @Test("buffered responses carry Content-Length and the keep-alive verdict")
    func serialize() {
        let response = HTTPResponse.json(status: 200, body: Data("{}".utf8))
        let text = String(decoding: response.serialize(keepAlive: true), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Type: application/json\r\n"))
        #expect(text.contains("Content-Length: 2\r\n"))
        #expect(text.contains("Connection: keep-alive\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{}"))
    }

    @Test("Connection: close is announced when not keeping alive")
    func serializeClose() {
        let text = String(
            decoding: HTTPResponse.text(status: 404, "nope").serialize(keepAlive: false),
            as: UTF8.self)
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.hasPrefix("HTTP/1.1 404 Not Found\r\n"))
    }

    @Test("a streamed response head declares chunked encoding and no length")
    func chunkedHead() {
        let head = String(
            decoding: HTTPChunked.head(status: 200, headers: SSE.headers, keepAlive: true),
            as: UTF8.self)
        #expect(head.contains("Content-Type: text/event-stream\r\n"))
        #expect(head.contains("Transfer-Encoding: chunked\r\n"))
        #expect(!head.contains("Content-Length"))
    }

    @Test("chunks are framed with a hex length")
    func chunkFraming() {
        let chunk = String(decoding: HTTPChunked.chunk(Data("hello".utf8)), as: UTF8.self)
        #expect(chunk == "5\r\nhello\r\n")
        #expect(HTTPChunked.chunk(Data()).isEmpty)
        #expect(String(decoding: HTTPChunked.terminator, as: UTF8.self) == "0\r\n\r\n")
    }

    @Test("a 16-byte chunk uses a hex length, not decimal")
    func chunkHexLength() {
        let chunk = String(
            decoding: HTTPChunked.chunk(Data(String(repeating: "x", count: 16).utf8)), as: UTF8.self)
        #expect(chunk.hasPrefix("10\r\n"))
    }
}

@Suite("SSE framing")
struct SSEFramingTests {

    @Test("an event is a data: line followed by a blank line")
    func event() {
        #expect(String(decoding: SSE.event("{\"a\":1}"), as: UTF8.self) == "data: {\"a\":1}\n\n")
    }

    @Test("the terminator is the literal [DONE] sentinel")
    func done() {
        #expect(String(decoding: SSE.done, as: UTF8.self) == "data: [DONE]\n\n")
    }

    /// A raw newline inside a `data:` payload would end the event early, so multi-line payloads
    /// must be split across several `data:` lines.
    @Test("multi-line payloads get one data: line each")
    func multiline() {
        #expect(String(decoding: SSE.event("a\nb"), as: UTF8.self) == "data: a\ndata: b\n\n")
    }
}

// MARK: - OpenAI types

@Suite("OpenAI JSON")
struct OpenAITypesTests {

    @Test("decodes a typical chat completion request")
    func decodeRequest() throws {
        let body = """
            {"model":"default","messages":[{"role":"user","content":"hi"}],
             "stream":true,"temperature":0.5,"max_tokens":128}
            """
        let parsed = try OpenAIJSON.decoder.decode(
            ChatCompletionRequest.self, from: Data(body.utf8))
        #expect(parsed.model == "default")
        #expect(parsed.messages == [ChatMessage(role: "user", content: "hi")])
        #expect(parsed.stream == true)
        #expect(parsed.temperature == 0.5)
        #expect(parsed.effectiveMaxTokens == 128)
    }

    @Test("max_completion_tokens wins over the legacy max_tokens")
    func maxCompletionTokens() throws {
        let body = """
            {"messages":[{"role":"user","content":"hi"}],"max_tokens":10,"max_completion_tokens":42}
            """
        let parsed = try OpenAIJSON.decoder.decode(
            ChatCompletionRequest.self, from: Data(body.utf8))
        #expect(parsed.effectiveMaxTokens == 42)
    }

    @Test("accepts array-of-parts message content")
    func partsContent() throws {
        let body = """
            {"messages":[{"role":"user","content":[{"type":"text","text":"hello "},
             {"type":"text","text":"world"}]}]}
            """
        let parsed = try OpenAIJSON.decoder.decode(
            ChatCompletionRequest.self, from: Data(body.utf8))
        #expect(parsed.messages.first?.content == "hello world")
    }

    @Test("encodes chunks as a single line, so SSE framing stays valid")
    func chunkIsSingleLine() throws {
        let chunk = ChatCompletionChunk(
            id: "chatcmpl-1", created: 1, model: "default",
            choices: [.init(index: 0, delta: .init(role: nil, content: "hi\nthere"), finishReason: nil)])
        let encoded = try OpenAIJSON.string(chunk)
        #expect(!encoded.contains("\n"))
    }

    @Test("nil delta fields are omitted rather than encoded as null")
    func omitsNilDeltaFields() throws {
        let chunk = ChatCompletionChunk(
            id: "x", created: 1, model: "default",
            choices: [.init(index: 0, delta: .init(role: "assistant", content: nil), finishReason: nil)])
        let encoded = try OpenAIJSON.string(chunk)
        #expect(encoded.contains("\"role\":\"assistant\""))
        #expect(!encoded.contains("\"content\""))
        #expect(!encoded.contains("null"))
    }

    @Test("the error envelope matches OpenAI's shape")
    func errorShape() throws {
        let response = OpenAIJSON.errorResponse(
            status: 400, message: "nope", param: "model", code: "model_not_found")
        let body = try json(response.body)
        let error = try #require(body["error"] as? [String: Any])
        #expect(response.status == 400)
        #expect(error["message"] as? String == "nope")
        #expect(error["type"] as? String == "invalid_request_error")
        #expect(error["param"] as? String == "model")
        #expect(error["code"] as? String == "model_not_found")
    }
}

// MARK: - Message mapping

@Suite("ChatMapping")
struct ChatMappingTests {

    @Test("a system message becomes instructions and the user message becomes the prompt")
    func systemAndUser() throws {
        let plan = try ChatMapping.plan([
            ChatMessage(role: "system", content: "be terse"),
            ChatMessage(role: "user", content: "hi"),
        ])
        #expect(plan.instructions == "be terse")
        #expect(plan.prompt == "hi")
        #expect(plan.history.isEmpty)
    }

    @Test("multiple system messages are joined")
    func multipleSystem() throws {
        let plan = try ChatMapping.plan([
            ChatMessage(role: "system", content: "one"),
            ChatMessage(role: "developer", content: "two"),
            ChatMessage(role: "user", content: "hi"),
        ])
        #expect(plan.instructions == "one\n\ntwo")
    }

    @Test("prior turns are kept in order for transcript replay")
    func multiTurn() throws {
        let plan = try ChatMapping.plan([
            ChatMessage(role: "user", content: "one"),
            ChatMessage(role: "assistant", content: "two"),
            ChatMessage(role: "user", content: "three"),
        ])
        #expect(plan.instructions == nil)
        #expect(
            plan.history == [
                ChatMessage(role: "user", content: "one"),
                ChatMessage(role: "assistant", content: "two"),
            ])
        #expect(plan.prompt == "three")
    }

    @Test("empty messages is a bad request")
    func emptyMessages() {
        #expect(throws: ServerError.badRequest("'messages' must not be empty", param: "messages")) {
            try ChatMapping.plan([])
        }
    }

    @Test("a trailing assistant message is rejected: there is nothing to generate from")
    func trailingAssistant() {
        #expect(throws: ServerError.self) {
            try ChatMapping.plan([
                ChatMessage(role: "user", content: "hi"),
                ChatMessage(role: "assistant", content: "hello"),
            ])
        }
    }

    @Test("a system-only conversation is rejected")
    func systemOnly() {
        #expect(throws: ServerError.self) {
            try ChatMapping.plan([ChatMessage(role: "system", content: "be terse")])
        }
    }

    @Test("unsupported roles are rejected")
    func unsupportedRole() {
        #expect(throws: ServerError.self) {
            try ChatMapping.plan([ChatMessage(role: "tool", content: "{}")])
        }
        #expect(throws: ServerError.self) {
            try ChatMapping.plan([ChatMessage(role: "wizard", content: "abracadabra")])
        }
    }
}

// MARK: - Routing

@Suite("GET /v1/models")
struct ModelsRouteTests {

    @Test("returns the catalog in OpenAI list shape")
    func listModels() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("GET", "/v1/models"), writer)

        let response = try #require(writer.buffered.first)
        #expect(response.status == 200)
        #expect(response.headers.contains { $0.name == "Content-Type" && $0.value == "application/json" })

        let body = try json(response.body)
        #expect(body["object"] as? String == "list")
        let data = try #require(body["data"] as? [[String: Any]])
        #expect(data.count == 4)
        #expect(data.map { $0["id"] as? String } == ModelCatalog.entries.map(\.name))
        #expect(data.allSatisfy { $0["object"] as? String == "model" })
        #expect(data.allSatisfy { $0["owned_by"] as? String == "apple" })
        #expect(data.allSatisfy { $0["created"] is Int })
    }

    @Test("a single model can be fetched by id")
    func singleModel() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("GET", "/v1/models/content-tagging"), writer)
        let body = try json(try #require(writer.buffered.first).body)
        #expect(body["id"] as? String == "content-tagging")
    }

    @Test("an unknown model id is a 400 with an OpenAI-shaped error")
    func unknownSingleModel() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("GET", "/v1/models/gpt-4"), writer)
        let response = try #require(writer.buffered.first)
        #expect(response.status == 400)
        #expect(try json(response.body)["error"] != nil)
    }

    @Test("an unknown route is a 404 with an OpenAI-shaped error")
    func unknownRoute() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("GET", "/v1/embeddings"), writer)
        let response = try #require(writer.buffered.first)
        #expect(response.status == 404)
        let error = try #require(try json(response.body)["error"] as? [String: Any])
        #expect((error["message"] as? String)?.contains("/v1/embeddings") == true)
    }

    @Test("the wrong method on a known route is a 405")
    func wrongMethod() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("DELETE", "/v1/models"), writer)
        #expect(try #require(writer.buffered.first).status == 405)
    }
}

@Suite("POST /v1/chat/completions (buffered)")
struct BufferedCompletionTests {

    @Test("returns a chat.completion object")
    func nonStreaming() async throws {
        let engine = FakeEngine(reply: "Hello there")
        let writer = RecordingResponseWriter()
        let body = """
            {"model":"default","messages":[{"role":"user","content":"hi"}]}
            """
        await makeRouter(engine).handle(
            request("POST", "/v1/chat/completions", body: body), writer)

        let response = try #require(writer.buffered.first)
        #expect(response.status == 200)

        let payload = try json(response.body)
        #expect(payload["object"] as? String == "chat.completion")
        #expect(payload["id"] as? String == "chatcmpl-test")
        #expect(payload["created"] as? Int == 1_700_000_000)
        #expect(payload["model"] as? String == "default")

        let choices = try #require(payload["choices"] as? [[String: Any]])
        #expect(choices.count == 1)
        #expect(choices[0]["finish_reason"] as? String == "stop")
        let message = try #require(choices[0]["message"] as? [String: Any])
        #expect(message["role"] as? String == "assistant")
        #expect(message["content"] as? String == "Hello there")

        let usage = try #require(payload["usage"] as? [String: Any])
        #expect(usage["prompt_tokens"] is Int)
        #expect(usage["completion_tokens"] is Int)
        #expect(usage["total_tokens"] is Int)
    }

    @Test("an omitted model falls back to the server default")
    func defaultModel() async throws {
        let engine = FakeEngine()
        let writer = RecordingResponseWriter()
        await makeRouter(engine).handle(
            request(
                "POST", "/v1/chat/completions",
                body: "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"), writer)
        #expect(engine.seen.model == "default")
        #expect(try json(try #require(writer.buffered.first).body)["model"] as? String == "default")
    }

    @Test("temperature and max_tokens reach the engine")
    func generationOptions() async throws {
        let engine = FakeEngine()
        let writer = RecordingResponseWriter()
        let body = """
            {"messages":[{"role":"user","content":"hi"}],"temperature":0.25,"max_tokens":64}
            """
        await makeRouter(engine).handle(
            request("POST", "/v1/chat/completions", body: body), writer)
        #expect(engine.seen.temperature == 0.25)
        #expect(engine.seen.maxTokens == 64)
    }

    @Test("a multi-turn conversation reaches the engine as history plus a prompt")
    func multiTurnReachesEngine() async throws {
        let engine = FakeEngine()
        let writer = RecordingResponseWriter()
        let body = """
            {"messages":[{"role":"system","content":"be terse"},
             {"role":"user","content":"one"},{"role":"assistant","content":"two"},
             {"role":"user","content":"three"}]}
            """
        await makeRouter(engine).handle(
            request("POST", "/v1/chat/completions", body: body), writer)

        let plan = try #require(engine.seen.plan)
        #expect(plan.instructions == "be terse")
        #expect(plan.history.count == 2)
        #expect(plan.prompt == "three")
    }

    @Test("an unknown model is a 400, not a 500")
    func unknownModel() async throws {
        let writer = RecordingResponseWriter()
        let body = """
            {"model":"gpt-4o","messages":[{"role":"user","content":"hi"}]}
            """
        await makeRouter().handle(request("POST", "/v1/chat/completions", body: body), writer)

        let response = try #require(writer.buffered.first)
        #expect(response.status == 400)
        let error = try #require(try json(response.body)["error"] as? [String: Any])
        #expect((error["message"] as? String)?.contains("gpt-4o") == true)
        #expect((error["message"] as? String)?.contains("default-permissive") == true)
        #expect(error["param"] as? String == "model")
        #expect(error["code"] as? String == "model_not_found")
    }

    @Test("an unknown model is rejected before the engine is asked to do any work")
    func unknownModelSkipsEngine() async throws {
        let engine = FakeEngine()
        let writer = RecordingResponseWriter()
        await makeRouter(engine).handle(
            request(
                "POST", "/v1/chat/completions",
                body: "{\"model\":\"nope\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"),
            writer)
        #expect(engine.seen.plan == nil)
    }

    @Test("unparseable JSON is a 400")
    func badJSON() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(
            request("POST", "/v1/chat/completions", body: "{not json"), writer)
        #expect(try #require(writer.buffered.first).status == 400)
    }

    @Test("an invalid message list is a 400 naming the offending param")
    func badMessages() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(
            request("POST", "/v1/chat/completions", body: "{\"messages\":[]}"), writer)
        let response = try #require(writer.buffered.first)
        #expect(response.status == 400)
        let error = try #require(try json(response.body)["error"] as? [String: Any])
        #expect(error["param"] as? String == "messages")
    }

    @Test("an engine failure becomes a 500 rather than no reply at all")
    func engineFailure() async throws {
        struct Boom: Error {}
        let engine = FakeEngine(error: Boom())
        let writer = RecordingResponseWriter()
        await makeRouter(engine).handle(
            request(
                "POST", "/v1/chat/completions",
                body: "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"), writer)
        let response = try #require(writer.buffered.first)
        #expect(response.status == 500)
        #expect(try json(response.body)["error"] != nil)
    }
}

@Suite("POST /v1/chat/completions (streaming)")
struct StreamingCompletionTests {

    private func stream(_ engine: any ChatEngine = FakeEngine()) async throws
        -> RecordingResponseWriter
    {
        let writer = RecordingResponseWriter()
        let body = """
            {"model":"default","messages":[{"role":"user","content":"hi"}],"stream":true}
            """
        await makeRouter(engine).handle(
            request("POST", "/v1/chat/completions", body: body), writer)
        return writer
    }

    /// Pulls the JSON payload out of each `data:` frame, dropping the `[DONE]` sentinel.
    private func chunks(_ writer: RecordingResponseWriter) throws -> [[String: Any]] {
        try writer.streamText
            .components(separatedBy: "\n\n")
            .filter { $0.hasPrefix("data: ") }
            .map { String($0.dropFirst("data: ".count)) }
            .filter { $0 != "[DONE]" }
            .map { try json(Data($0.utf8)) }
    }

    @Test("streams as text/event-stream")
    func contentType() async throws {
        let writer = try await stream()
        #expect(writer.streamStatus == 200)
        #expect(
            writer.streamHeaders.contains {
                $0.name == "Content-Type" && $0.value == "text/event-stream"
            })
        #expect(writer.streamEnded)
        #expect(writer.buffered.isEmpty)
    }

    @Test("terminates with the [DONE] sentinel")
    func done() async throws {
        let writer = try await stream()
        #expect(writer.streamText.hasSuffix("data: [DONE]\n\n"))
    }

    @Test("every frame is a chat.completion.chunk sharing one id")
    func chunkShape() async throws {
        let writer = try await stream()
        let chunks = try chunks(writer)
        #expect(chunks.allSatisfy { $0["object"] as? String == "chat.completion.chunk" })
        #expect(chunks.allSatisfy { $0["id"] as? String == "chatcmpl-test" })
        #expect(chunks.allSatisfy { $0["model"] as? String == "default" })
    }

    @Test("the first chunk announces the assistant role and carries no content")
    func firstChunkRole() async throws {
        let chunks = try chunks(try await stream())
        let delta = try #require(
            (chunks.first?["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])
        #expect(delta["role"] as? String == "assistant")
        #expect(delta["content"] == nil)
    }

    /// The whole point of `SnapshotDiffer`: the framework's cumulative snapshots must arrive as
    /// OpenAI deltas that concatenate back into the answer exactly once.
    @Test("content deltas concatenate into the full reply, with no repetition")
    func deltasConcatenate() async throws {
        let engine = FakeEngine(deltas: ["Hel", "lo, ", "world"])
        let chunks = try chunks(try await stream(engine))
        let text = chunks.compactMap {
            (($0["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])?["content"]
                as? String
        }.joined()
        #expect(text == "Hello, world")
    }

    @Test("the last chunk before [DONE] carries finish_reason stop")
    func finishReason() async throws {
        let chunks = try chunks(try await stream())
        let choices = try #require(chunks.last?["choices"] as? [[String: Any]])
        #expect(choices.first?["finish_reason"] as? String == "stop")
        #expect(chunks.dropLast().allSatisfy { chunk in
            ((chunk["choices"] as? [[String: Any]])?.first?["finish_reason"]) == nil
        })
    }

    /// Headers are already on the wire by the time generation fails, so the error has to be
    /// delivered inside the stream and the stream still has to be closed properly.
    @Test("a mid-stream failure is reported in-band and still terminates the stream")
    func midStreamError() async throws {
        struct Boom: Error {}
        let writer = try await stream(FakeEngine(error: Boom()))
        #expect(writer.streamStatus == 200)
        #expect(writer.streamText.contains("\"error\""))
        #expect(writer.streamText.hasSuffix("data: [DONE]\n\n"))
        #expect(writer.streamEnded)
    }

    /// The streamed and buffered paths must describe the same failure identically, and neither
    /// may leak the CLI's phrasing (`--continue`, `-m default-permissive`) to an HTTP client.
    @Test("streamed and buffered errors carry the same message")
    func errorMessagesAgree() async throws {
        struct Boom: Error {}
        let streamed = try await stream(FakeEngine(error: Boom())).streamText

        let bufferedWriter = RecordingResponseWriter()
        await makeRouter(FakeEngine(error: Boom())).handle(
            request(
                "POST", "/v1/chat/completions",
                body: "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"), bufferedWriter)
        let response = try #require(bufferedWriter.buffered.first)
        let buffered = try #require(try json(response.body)["error"] as? [String: Any])
        let message = try #require(buffered["message"] as? String)

        #expect(streamed.contains(message))
        #expect(!streamed.contains("--continue"))
        #expect(!message.contains("--continue"))
    }
}

@Suite("generation error mapping")
struct GenerationErrorMappingTests {

    @Test("an unknown model error maps to a 400 naming the model")
    func unknownModel() throws {
        let response = Router.errorResponse(
            for: LlmacError.unknownModel("nope", available: ["default"]))
        #expect(response.status == 400)
        let error = try #require(try json(response.body)["error"] as? [String: Any])
        #expect(error["code"] as? String == "model_not_found")
        #expect((error["message"] as? String)?.contains("nope") == true)
    }

    @Test("an unclassified error maps to a 500")
    func unknownError() throws {
        struct Boom: Error {}
        #expect(Router.errorResponse(for: Boom()).status == 500)
    }
}

@Suite("CORS")
struct CORSTests {

    @Test("preflight is answered")
    func preflight() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("OPTIONS", "/v1/chat/completions"), writer)
        let response = try #require(writer.buffered.first)
        #expect(response.status == 200)
        #expect(response.headers.contains { $0.name == "Access-Control-Allow-Origin" })
    }

    @Test("normal responses are cross-origin readable")
    func responsesCarryCORS() async throws {
        let writer = RecordingResponseWriter()
        await makeRouter().handle(request("GET", "/v1/models"), writer)
        #expect(
            try #require(writer.buffered.first).headers.contains {
                $0.name == "Access-Control-Allow-Origin" && $0.value == "*"
            })
    }
}
