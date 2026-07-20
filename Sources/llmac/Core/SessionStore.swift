import Foundation
import FoundationModels

/// The on-disk shape of a stored conversation.
///
/// `Transcript` is `Codable` and `LanguageModelSession(model:tools:transcript:)` rehydrates it, so
/// the record is just the transcript plus enough metadata for `llmac logs` to render a listing
/// without decoding every transcript body.
struct ConversationRecord: Codable {
    /// Schema version. Bump whenever the field set changes incompatibly; `list()` skips records it
    /// cannot decode, so a newer writer never breaks an older reader's listing.
    var version: Int
    var id: String
    var created: Date
    var updated: Date
    /// A `ModelCatalog` entry name, not a raw framework identifier.
    var model: String
    /// First ~60 characters of the opening user prompt, collapsed to a single line.
    var title: String
    var transcript: Transcript

    static let currentVersion = 1

    init(
        version: Int = ConversationRecord.currentVersion,
        id: String,
        created: Date,
        updated: Date,
        model: String,
        title: String,
        transcript: Transcript
    ) {
        self.version = version
        self.id = id
        self.created = created
        self.updated = updated
        self.model = model
        self.title = title
        self.transcript = transcript
    }

    /// Builds a listing title from a prompt: newlines and runs of whitespace collapse to single
    /// spaces, then the result is cut to `limit` characters on a word boundary when one is close by.
    static func title(from prompt: String, limit: Int = 60) -> String {
        let collapsed = prompt
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        if collapsed.count <= limit { return collapsed }
        let cut = collapsed.prefix(limit)
        // Prefer breaking at the last space so the title does not end mid-word, but only when that
        // space is in the final quarter — otherwise a single long token would truncate to nothing.
        if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < limit / 4 {
            return String(cut[cut.startIndex..<space]) + "\u{2026}"
        }
        return String(cut) + "\u{2026}"
    }
}

/// Conversation persistence: `~/.llmac/conversations/<id>.json`, plus `~/.llmac/last` naming the
/// most recently written id so `llmac -c` can resume without an explicit id.
enum SessionStore {

    // MARK: - Locations

    /// Test seam. When set, all reads and writes are rooted here instead of `~/.llmac`, which keeps
    /// tests off the real user directory. Not exposed outside the module.
    nonisolated(unsafe) static var baseOverride: URL?

    /// `~/.llmac`, or `$LLMAC_HOME` when set, or the test override. Not created until something
    /// is written.
    static var base: URL {
        if let baseOverride { return baseOverride }
        if let home = ProcessInfo.processInfo.environment["LLMAC_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(
            path: ".llmac", directoryHint: .isDirectory)
    }

    /// `~/.llmac/conversations`, created on demand.
    static var root: URL {
        let url = base.appending(path: "conversations", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `~/.llmac/last` — a single line holding the most recently saved conversation id.
    static var lastPointer: URL {
        base.appending(path: "last", directoryHint: .notDirectory)
    }

    static func url(for id: String) -> URL {
        root.appending(path: "\(id).json", directoryHint: .notDirectory)
    }

    // MARK: - Coding

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Stored records are small and occasionally hand-inspected; readability beats bytes.
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Identity

    /// Eight lowercase hex characters. Short enough to retype, and with ~4.3 billion values
    /// collisions are not a practical concern for a per-user conversation log.
    static func newID() -> String {
        let value = UInt32.random(in: 0...UInt32.max)
        return String(format: "%08x", value)
    }

    // MARK: - Read / write

    static func save(_ record: ConversationRecord) throws {
        let data = try encoder.encode(record)
        try data.write(to: url(for: record.id), options: .atomic)
        // The pointer is best-effort metadata; a failure here must not lose the conversation that
        // was just written successfully.
        try? Data(record.id.utf8).write(to: lastPointer, options: .atomic)
    }

    static func load(id: String) throws -> ConversationRecord {
        let location = url(for: id)
        guard let data = try? Data(contentsOf: location) else {
            throw LlmacError.unknownConversation(id)
        }
        do {
            return try decoder.decode(ConversationRecord.self, from: data)
        } catch {
            // A record written by a newer OS may carry transcript entries this build cannot model.
            throw LlmacError.unknownConversation(id)
        }
    }

    static func loadLast() throws -> ConversationRecord {
        guard let data = try? Data(contentsOf: lastPointer),
            let id = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !id.isEmpty
        else {
            throw LlmacError.noConversations
        }
        return try load(id: id)
    }

    /// Newest first, by `updated`.
    ///
    /// Records that fail to decode are skipped rather than thrown: a transcript written by a later
    /// macOS may use entry shapes this build does not know, and one such file must not make the
    /// whole listing unusable.
    static func list() throws -> [ConversationRecord] {
        let contents =
            (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil)) ?? []
        let records = contents
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> ConversationRecord? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(ConversationRecord.self, from: data)
            }
        return records.sorted { $0.updated > $1.updated }
    }

    static func delete(id: String) throws {
        try FileManager.default.removeItem(at: url(for: id))
    }

    // MARK: - Trimming

    /// Roughly four characters per token. Used only when the real tokenizer is unreachable — see
    /// `trim(_:model:reserving:)`.
    static func estimatedTokens(for entry: Transcript.Entry) -> Int {
        // `Transcript.Entry` is `CustomStringConvertible` and its description covers every case
        // (instructions, prompt, response, tool calls, tool output) without switching on a shape
        // that may gain cases in a later OS.
        max(1, String(describing: entry).count / 4)
    }

    static func estimatedTokens(for entries: [Transcript.Entry]) -> Int {
        entries.reduce(0) { $0 + estimatedTokens(for: $1) }
    }

    /// Drops the oldest entries until the transcript fits in `contextSize - reserving`, always
    /// keeping any leading instructions entry.
    ///
    /// Note this is `async` even though the trimming itself is not: the only exact token counter,
    /// `SystemLanguageModel.tokenCount(for:)`, is `async throws`.
    ///
    /// Two things can send this down the estimate path instead. `tokenCount(for:)` is macOS 26.4+
    /// and, unlike `contextSize`, is *not* `@backDeployed`, so on 26.0–26.3 it does not exist at
    /// all; and even on 26.4+ it fails when the model is unreachable (Apple Intelligence disabled,
    /// assets still downloading). Either way the fallback is ~4 characters per token, which runs a
    /// little conservative and so keeps a resumed session under budget.
    static func trim(_ transcript: Transcript, model: SystemLanguageModel, reserving: Int) async
        -> Transcript
    {
        let budget = model.contextSize - reserving
        let entries = Array(transcript)

        // Probe the real tokenizer once. If it answers, use it for the whole run; if not, estimate
        // for the whole run rather than mixing two scales mid-loop.
        var exactCount: (([Transcript.Entry]) async -> Int)?
        if #available(macOS 26.4, *) {
            if (try? await model.tokenCount(for: entries)) != nil {
                exactCount = { entries in
                    (try? await model.tokenCount(for: entries)) ?? estimatedTokens(for: entries)
                }
            }
        }
        let count = exactCount ?? { entries in estimatedTokens(for: entries) }

        let kept = await trim(entries: entries, budget: budget, count: count)
        return Transcript(entries: kept)
    }

    /// The trimming algorithm proper, with token counting injected so it can be tested without a
    /// live model.
    ///
    /// A leading `.instructions` entry is pinned: it carries the system prompt, and dropping it
    /// would silently change the assistant's behaviour on resume. Everything after it is dropped
    /// oldest-first. If the pinned entry alone exceeds the budget it is still returned — the caller
    /// gets a context-window error from the framework, which is more honest than returning an
    /// empty transcript.
    static func trim(
        entries: [Transcript.Entry],
        budget: Int,
        count: ([Transcript.Entry]) async -> Int
    ) async -> [Transcript.Entry] {
        guard !entries.isEmpty else { return entries }

        var pinned: [Transcript.Entry] = []
        var rest = entries
        if case .instructions = entries[0] {
            pinned = [entries[0]]
            rest = Array(entries.dropFirst())
        }

        var dropped = 0
        while dropped <= rest.count {
            let candidate = pinned + rest.dropFirst(dropped)
            if await count(candidate) <= budget { return candidate }
            dropped += 1
        }
        return pinned
    }
}
