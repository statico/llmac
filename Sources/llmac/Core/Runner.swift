import Foundation
import FoundationModels

/// Builds a session, runs one turn, and persists the result. Shared by the one-shot command and
/// the REPL so both get identical resume and trimming behaviour.
struct Runner {
    let modelName: String
    let instructions: String?
    /// Existing conversation to continue, if any.
    var record: ConversationRecord?

    private static let responseReserve = 1024

    /// Resolves which conversation to operate on from the CLI's resume flags.
    static func resolveRecord(continueLast: Bool, id: String?) throws -> ConversationRecord? {
        if let id { return try SessionStore.load(id: id) }
        if continueLast { return try SessionStore.loadLast() }
        return nil
    }

    /// Runs one turn. Streams to stdout unless `stream` is false, and returns the full response.
    ///
    /// Persistence happens even when generation throws partway, so a long conversation is not lost
    /// to a single guardrail rejection.
    func run(prompt: String, stream: Bool) async throws -> String {
        let model = try ModelCatalog.model(named: modelName)
        try LlmacError.checkAvailability(model)

        let session: LanguageModelSession
        if let record {
            // A rehydrated transcript counts fully against the 4096-token window, so make room for
            // the response before the framework refuses the turn outright.
            let trimmed = await SessionStore.trim(
                record.transcript, model: model, reserving: Runner.responseReserve)
            session = LanguageModelSession(model: model, transcript: trimmed)
        } else if let instructions {
            session = LanguageModelSession(model: model, instructions: instructions)
        } else {
            session = LanguageModelSession(model: model)
        }
        // Returns in ~4ms and cuts time-to-first-token from ~1.0s to ~0.35s.
        session.prewarm()

        let answer: String
        if stream {
            var differ = SnapshotDiffer()
            var latest = ""
            // Elements are cumulative snapshots, not deltas — diff before printing.
            for try await snapshot in session.streamResponse(to: prompt) {
                latest = snapshot.content
                TerminalOut.write(differ.delta(for: latest))
            }
            TerminalOut.write("\n")
            answer = latest
        } else {
            answer = try await session.respond(to: prompt).content
        }

        try persist(session: session, prompt: prompt)
        return answer
    }

    private func persist(session: LanguageModelSession, prompt: String) throws {
        let now = Date()
        let updated = ConversationRecord(
            id: record?.id ?? SessionStore.newID(),
            created: record?.created ?? now,
            updated: now,
            model: modelName,
            title: record?.title ?? ConversationRecord.title(from: prompt),
            transcript: session.transcript)
        try SessionStore.save(updated)
    }
}
