import Foundation
import Network

// A hand-rolled HTTP/1.1 server over Network.framework.
//
// The project's stated goal is "as tiny as possible": swift-argument-parser is the only
// dependency, so no NIO/Vapor/Hummingbird. What we need is a small subset of HTTP/1.1:
// request line + headers, Content-Length bodies, keep-alive, and chunked responses for SSE.
//
// The parsing half is deliberately pure (no Network types) so it can be unit tested without
// opening a socket.

// MARK: - Requests

/// A fully received HTTP request.
struct HTTPRequest: Equatable {
    var method: String
    /// The request target with any query string stripped, e.g. `/v1/models`.
    var path: String
    /// The raw query string (without `?`), empty when absent.
    var query: String
    /// `HTTP/1.1` or `HTTP/1.0`.
    var version: String
    /// Header names are lowercased on ingest; values keep their original casing.
    var headers: [(name: String, value: String)]
    var body: Data

    static func == (lhs: HTTPRequest, rhs: HTTPRequest) -> Bool {
        lhs.method == rhs.method && lhs.path == rhs.path && lhs.query == rhs.query
            && lhs.version == rhs.version && lhs.body == rhs.body
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }

    /// Case-insensitive single-header lookup.
    func header(_ name: String) -> String? {
        let wanted = name.lowercased()
        return headers.first(where: { $0.name == wanted })?.value
    }

    /// HTTP/1.1 defaults to persistent connections; HTTP/1.0 defaults to closing.
    var wantsKeepAlive: Bool {
        let connection = header("connection")?.lowercased()
        if version == "HTTP/1.0" {
            return connection?.contains("keep-alive") ?? false
        }
        return !(connection?.contains("close") ?? false)
    }
}

enum HTTPParseError: Error, Equatable, CustomStringConvertible {
    case malformedRequestLine(String)
    case malformedHeader(String)
    case invalidContentLength(String)
    case unsupportedTransferEncoding(String)
    case headersTooLarge
    case bodyTooLarge

    var description: String {
        switch self {
        case .malformedRequestLine(let line): return "malformed request line: \(line)"
        case .malformedHeader(let line): return "malformed header: \(line)"
        case .invalidContentLength(let value): return "invalid Content-Length: \(value)"
        case .unsupportedTransferEncoding(let value):
            return "unsupported Transfer-Encoding: \(value)"
        case .headersTooLarge: return "request headers too large"
        case .bodyTooLarge: return "request body too large"
        }
    }
}

/// Incremental HTTP/1.1 request parser.
///
/// `NWConnection.receive` hands back arbitrary byte boundaries: a request line can arrive split
/// mid-token, and a body virtually always spans multiple reads. So bytes are accumulated and
/// `nextRequest()` only yields once a *whole* request (headers plus a Content-Length-satisfied
/// body) is present. Anything left over stays buffered for the next pipelined request.
struct HTTPRequestParser {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 16 * 1024 * 1024

    private(set) var buffer = Data()

    init() {}

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Returns the next complete request, or `nil` when more bytes are needed.
    mutating func nextRequest() throws -> HTTPRequest? {
        guard let headerEnd = Self.findHeaderTerminator(in: buffer) else {
            if buffer.count > Self.maxHeaderBytes { throw HTTPParseError.headersTooLarge }
            return nil
        }
        if headerEnd.end > Self.maxHeaderBytes { throw HTTPParseError.headersTooLarge }

        let headerBytes = buffer.prefix(headerEnd.start)
        let head = try Self.parseHead(String(decoding: headerBytes, as: UTF8.self))

        if let encoding = head.headers.first(where: { $0.name == "transfer-encoding" })?.value,
            !encoding.trimmingCharacters(in: .whitespaces).lowercased().isEmpty,
            encoding.trimmingCharacters(in: .whitespaces).lowercased() != "identity"
        {
            // Chunked request bodies are not needed by any client we target and are a genuine
            // source of subtle bugs; reject loudly rather than half-support them.
            throw HTTPParseError.unsupportedTransferEncoding(encoding)
        }

        var contentLength = 0
        if let raw = head.headers.first(where: { $0.name == "content-length" })?.value {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard let parsed = Int(trimmed), parsed >= 0 else {
                throw HTTPParseError.invalidContentLength(raw)
            }
            guard parsed <= Self.maxBodyBytes else { throw HTTPParseError.bodyTooLarge }
            contentLength = parsed
        }

        let bodyStart = headerEnd.end
        let available = buffer.count - bodyStart
        guard available >= contentLength else { return nil }  // partial body: wait for more

        let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
        // Re-base the buffer so all offsets stay zero-based.
        buffer = Data(buffer[(bodyStart + contentLength)...])

        return HTTPRequest(
            method: head.method,
            path: head.path,
            query: head.query,
            version: head.version,
            headers: head.headers,
            body: body)
    }

    /// Locates the blank line ending the header block, tolerating bare-LF line endings.
    /// Returns the offset the headers end at and the offset the body starts at.
    static func findHeaderTerminator(in data: Data) -> (start: Int, end: Int)? {
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {  // LF
                // "\n\n"
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { return (i, i + 2) }
                // "\n\r\n"
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A {
                    return (i, i + 3)
                }
            }
            i += 1
        }
        return nil
    }

    private struct Head {
        var method: String
        var path: String
        var query: String
        var version: String
        var headers: [(name: String, value: String)]
    }

    private static func parseHead(_ text: String) throws -> Head {
        // CRLF must be normalized before splitting: Swift treats "\r\n" as a *single* extended
        // grapheme cluster, so `split(separator: "\n")` on a real HTTP head matches nothing and
        // silently yields one giant "line".
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.hasSuffix("\r") ? String($0.dropLast()) : String($0)
        }
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPParseError.malformedRequestLine(lines.first ?? "")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3 else { throw HTTPParseError.malformedRequestLine(requestLine) }
        let method = parts[0]
        let target = parts[1]
        let version = parts[2]
        guard version.hasPrefix("HTTP/") else {
            throw HTTPParseError.malformedRequestLine(requestLine)
        }

        var path = target
        var query = ""
        if let mark = target.firstIndex(of: "?") {
            path = String(target[target.startIndex..<mark])
            query = String(target[target.index(after: mark)...])
        }

        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                throw HTTPParseError.malformedHeader(line)
            }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard !name.isEmpty else { throw HTTPParseError.malformedHeader(line) }
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }

        return Head(method: method, path: path, query: query, version: version, headers: headers)
    }
}

// MARK: - Responses

/// A buffered response, serialized with an explicit Content-Length.
struct HTTPResponse {
    var status: Int
    var headers: [(name: String, value: String)]
    var body: Data

    init(status: Int, headers: [(name: String, value: String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func json(status: Int, body: Data) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: [("Content-Type", "application/json")],
            body: body)
    }

    static func text(status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: [("Content-Type", "text/plain; charset=utf-8")],
            body: Data(message.utf8))
    }

    func serialize(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        for header in headers {
            head += "\(header.name): \(header.value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

enum HTTPStatus {
    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status \(status)"
        }
    }
}

/// Chunked transfer-encoding framing. Streaming responses have no known length up front, so each
/// SSE event goes out as its own chunk and the stream ends with the zero-length terminator.
enum HTTPChunked {
    static func head(status: Int, headers: [(name: String, value: String)], keepAlive: Bool) -> Data {
        var text = "HTTP/1.1 \(status) \(HTTPStatus.reason(status))\r\n"
        for header in headers {
            text += "\(header.name): \(header.value)\r\n"
        }
        text += "Transfer-Encoding: chunked\r\n"
        text += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        text += "\r\n"
        return Data(text.utf8)
    }

    static func chunk(_ payload: Data) -> Data {
        guard !payload.isEmpty else { return Data() }
        var out = Data(String(format: "%llX\r\n", UInt64(payload.count)).utf8)
        out.append(payload)
        out.append(Data("\r\n".utf8))
        return out
    }

    static let terminator = Data("0\r\n\r\n".utf8)
}

/// Server-Sent Events framing.
enum SSE {
    /// One `data:` event. Multi-line payloads get one `data:` line each, per the spec.
    static func event(_ payload: String) -> Data {
        let lines = payload.split(separator: "\n", omittingEmptySubsequences: false)
        let text = lines.map { "data: \($0)\n" }.joined() + "\n"
        return Data(text.utf8)
    }

    static var done: Data { event("[DONE]") }

    static let headers: [(name: String, value: String)] = [
        ("Content-Type", "text/event-stream"),
        ("Cache-Control", "no-cache"),
        ("X-Accel-Buffering", "no"),
    ]
}

// MARK: - Writing

/// What a request handler is handed to produce its reply. Buffered and streaming responses both
/// go through here, which keeps handlers free of Network.framework types (and testable with a
/// recording implementation).
protocol HTTPResponseWriter: AnyObject, Sendable {
    func send(_ response: HTTPResponse) async throws
    func beginStream(status: Int, headers: [(name: String, value: String)]) async throws
    func writeStream(_ data: Data) async throws
    func endStream() async throws
}

/// Test double that records everything written.
final class RecordingResponseWriter: HTTPResponseWriter, @unchecked Sendable {
    private(set) var buffered: [HTTPResponse] = []
    private(set) var streamStatus: Int?
    private(set) var streamHeaders: [(name: String, value: String)] = []
    private(set) var streamBody = Data()
    private(set) var streamEnded = false

    func send(_ response: HTTPResponse) async throws { buffered.append(response) }

    func beginStream(status: Int, headers: [(name: String, value: String)]) async throws {
        streamStatus = status
        streamHeaders = headers
    }

    func writeStream(_ data: Data) async throws { streamBody.append(data) }

    func endStream() async throws { streamEnded = true }

    var streamText: String { String(decoding: streamBody, as: UTF8.self) }
}

// MARK: - Connections

/// async/await veneer over a single `NWConnection`.
private final class Socket: @unchecked Sendable {
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start(on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = Resumed()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { cont.resume() }
                case .failed(let error):
                    if resumed.claim() { cont.resume(throwing: error) }
                case .cancelled:
                    if resumed.claim() { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Returns `nil` at end of stream.
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(returning: nil)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume()
                    }
                })
        }
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

/// One-shot latch guarding a continuation that several callback paths can reach.
private final class Resumed: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Writes one response for one request on a live socket.
private final class SocketResponseWriter: HTTPResponseWriter, @unchecked Sendable {
    private let socket: Socket
    let keepAlive: Bool
    private var streaming = false
    private(set) var responded = false

    init(socket: Socket, keepAlive: Bool) {
        self.socket = socket
        self.keepAlive = keepAlive
    }

    func send(_ response: HTTPResponse) async throws {
        guard !responded else { return }
        responded = true
        try await socket.send(response.serialize(keepAlive: keepAlive))
    }

    func beginStream(status: Int, headers: [(name: String, value: String)]) async throws {
        guard !responded else { return }
        responded = true
        streaming = true
        try await socket.send(HTTPChunked.head(status: status, headers: headers, keepAlive: keepAlive))
    }

    func writeStream(_ data: Data) async throws {
        guard streaming else { return }
        try await socket.send(HTTPChunked.chunk(data))
    }

    func endStream() async throws {
        guard streaming else { return }
        streaming = false
        try await socket.send(HTTPChunked.terminator)
    }
}

// MARK: - Server

typealias HTTPHandler = @Sendable (HTTPRequest, any HTTPResponseWriter) async -> Void

/// Minimal HTTP/1.1 server. Each accepted connection runs in its own `Task`, so connections are
/// served concurrently; requests within one connection are handled in order (keep-alive).
final class HTTPServer: @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let handler: HTTPHandler
    private let queue = DispatchQueue(label: "llmac.http", attributes: .concurrent)

    init(host: String, port: UInt16, handler: @escaping HTTPHandler) {
        self.host = host
        self.port = port
        self.handler = handler
    }

    /// Blocks until the surrounding task is cancelled or the listener fails.
    func run(onReady: (@Sendable (UInt16) -> Void)? = nil) async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let tcp = parameters.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LlmacError.generation("invalid port \(port)")
        }
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)

        let listener = try NWListener(using: parameters)
        let handler = self.handler
        let queue = self.queue

        let connections = TaskBag()

        listener.newConnectionHandler = { connection in
            connections.add(
                Task {
                    await HTTPServer.serve(connection: connection, queue: queue, handler: handler)
                })
        }

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (cont: CheckedContinuation<Void, Error>) in
                    let resumed = Resumed()
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            onReady?(listener.port?.rawValue ?? self.port)
                        case .failed(let error):
                            if resumed.claim() { cont.resume(throwing: error) }
                        case .cancelled:
                            if resumed.claim() { cont.resume(throwing: CancellationError()) }
                        default:
                            break
                        }
                    }
                    listener.start(queue: queue)
                }
            } onCancel: {
                listener.cancel()
            }
        } catch is CancellationError {
            connections.cancelAll()
            return
        } catch {
            listener.cancel()
            connections.cancelAll()
            throw error
        }
    }

    private static func serve(
        connection: NWConnection, queue: DispatchQueue, handler: @escaping HTTPHandler
    ) async {
        let socket = Socket(connection)
        defer { socket.close() }
        do {
            try await socket.start(on: queue)
            var parser = HTTPRequestParser()

            loop: while !Task.isCancelled {
                // Drain everything already buffered before reading again: a single receive can
                // deliver several pipelined requests.
                while true {
                    let request: HTTPRequest?
                    do {
                        request = try parser.nextRequest()
                    } catch let error as HTTPParseError {
                        let status = error == .headersTooLarge ? 431 : 400
                        let writer = SocketResponseWriter(socket: socket, keepAlive: false)
                        try? await writer.send(.text(status: status, "\(error)\n"))
                        break loop
                    }
                    guard let request else { break }

                    let keepAlive = request.wantsKeepAlive
                    let writer = SocketResponseWriter(socket: socket, keepAlive: keepAlive)
                    await handler(request, writer)
                    if !writer.responded {
                        try? await writer.send(.text(status: 500, "no response produced\n"))
                    }
                    if !keepAlive { break loop }
                }

                guard let chunk = try await socket.receive() else { break }
                parser.append(chunk)
            }
        } catch {
            // A dropped connection is routine; nothing useful to report.
        }
    }
}

/// Tracks in-flight connection tasks so they can be cancelled when the listener stops.
private final class TaskBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    func add(_ task: Task<Void, Never>) {
        lock.lock()
        tasks.removeAll { $0.isCancelled }
        tasks.append(task)
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        let current = tasks
        tasks.removeAll()
        lock.unlock()
        for task in current { task.cancel() }
    }
}
