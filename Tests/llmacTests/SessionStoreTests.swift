import Foundation
import FoundationModels
import Testing

@testable import llmac

/// Every test runs against a throwaway directory so the real `~/.llmac` is never touched.
/// `SessionStore.baseOverride` is process-global, so the suite is serialized.
@Suite(.serialized)
struct SessionStoreTests {

    /// Points the store at a fresh temp directory for the duration of `body`, then restores.
    private func withTempStore<T>(_ body: () throws -> T) rethrows -> T {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "llmac-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previous = SessionStore.baseOverride
        SessionStore.baseOverride = dir
        defer {
            SessionStore.baseOverride = previous
            try? FileManager.default.removeItem(at: dir)
        }
        return try body()
    }

    private func record(
        id: String = SessionStore.newID(),
        created: Date = Date(),
        updated: Date = Date(),
        model: String = ModelCatalog.defaultName,
        title: String = "a title",
        prompt: String = "hello",
        response: String = "hi"
    ) -> ConversationRecord {
        let transcript = Transcript(entries: [
            .prompt(.init(segments: [.text(.init(content: prompt))])),
            .response(.init(assetIDs: [], segments: [.text(.init(content: response))])),
        ])
        return ConversationRecord(
            id: id, created: created, updated: updated, model: model, title: title,
            transcript: transcript)
    }

    private func instructionsEntry(_ text: String) -> Transcript.Entry {
        .instructions(.init(segments: [.text(.init(content: text))], toolDefinitions: []))
    }

    private func promptEntry(_ text: String) -> Transcript.Entry {
        .prompt(.init(segments: [.text(.init(content: text))]))
    }

    /// `Transcript.Entry` equality includes a randomly generated `id`, so two entries built from the
    /// same text are never `==`. Assertions therefore compare extracted text instead.
    private func text(of entry: Transcript.Entry) -> String {
        let segments: [Transcript.Segment]
        switch entry {
        case .instructions(let instructions): segments = instructions.segments
        case .prompt(let prompt): segments = prompt.segments
        case .response(let response): segments = response.segments
        case .toolOutput(let output): segments = output.segments
        default: segments = []
        }
        return segments.compactMap {
            if case .text(let segment) = $0 { return segment.content }
            return nil
        }.joined(separator: " ")
    }

    private func texts(of entries: [Transcript.Entry]) -> [String] {
        entries.map(text(of:))
    }

    // MARK: - Identity

    @Test func newIDIsEightLowercaseHexCharacters() {
        for _ in 0..<200 {
            let id = SessionStore.newID()
            #expect(id.count == 8)
            #expect(id.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        }
    }

    @Test func newIDIsNotConstant() {
        let ids = Set((0..<200).map { _ in SessionStore.newID() })
        // Collisions are possible but 200 draws from 2^32 colliding into fewer than 190 distinct
        // values would mean the generator is broken, not unlucky.
        #expect(ids.count > 190)
    }

    // MARK: - Round-tripping

    @Test func savedRecordRoundTripsThroughJSON() throws {
        try withTempStore {
            let original = record(title: "round trip", prompt: "what is swift", response: "a language")
            try SessionStore.save(original)

            let loaded = try SessionStore.load(id: original.id)
            #expect(loaded.id == original.id)
            #expect(loaded.version == ConversationRecord.currentVersion)
            #expect(loaded.model == original.model)
            #expect(loaded.title == "round trip")
            #expect(loaded.transcript == original.transcript)
            // ISO8601 encoding drops sub-second precision, so compare at whole-second granularity.
            #expect(abs(loaded.created.timeIntervalSince(original.created)) < 1)
        }
    }

    @Test func saveWritesTheLastPointerAndLoadLastFollowsIt() throws {
        try withTempStore {
            let first = record(id: "aaaaaaaa")
            let second = record(id: "bbbbbbbb")
            try SessionStore.save(first)
            try SessionStore.save(second)

            try #expect(SessionStore.loadLast().id == "bbbbbbbb")

            // Saving the older one again re-points `last` at it.
            try SessionStore.save(first)
            try #expect(SessionStore.loadLast().id == "aaaaaaaa")
        }
    }

    @Test func loadLastThrowsNoConversationsWhenNothingIsStored() throws {
        try withTempStore {
            #expect(throws: LlmacError.self) { try SessionStore.loadLast() }
        }
    }

    @Test func loadThrowsUnknownConversationForAMissingID() throws {
        try withTempStore {
            #expect(throws: LlmacError.self) { try SessionStore.load(id: "deadbeef") }
        }
    }

    @Test func rootIsCreatedOnDemand() throws {
        try withTempStore {
            let root = SessionStore.root
            #expect(FileManager.default.fileExists(atPath: root.path))
            #expect(root.lastPathComponent == "conversations")
        }
    }

    // MARK: - Listing

    @Test func listReturnsNewestFirst() throws {
        try withTempStore {
            let now = Date()
            let old = record(id: "00000001", updated: now.addingTimeInterval(-3600), title: "old")
            let middle = record(id: "00000002", updated: now.addingTimeInterval(-60), title: "middle")
            let newest = record(id: "00000003", updated: now, title: "newest")

            // Saved out of order to prove the sort is on `updated`, not on write or directory order.
            try SessionStore.save(middle)
            try SessionStore.save(newest)
            try SessionStore.save(old)

            let listed = try SessionStore.list()
            #expect(listed.map(\.id) == ["00000003", "00000002", "00000001"])
        }
    }

    @Test func listIsEmptyWhenNothingIsStored() throws {
        try withTempStore {
            try #expect(SessionStore.list().isEmpty)
        }
    }

    @Test func listSkipsCorruptAndUndecodableFiles() throws {
        try withTempStore {
            let good = record(id: "0000000a", title: "good")
            try SessionStore.save(good)

            // Not JSON at all.
            try Data("this is not json".utf8)
                .write(to: SessionStore.url(for: "0000000b"))
            // Valid JSON, but not a ConversationRecord — stands in for a schema this build predates.
            try Data(#"{"version":99,"unexpected":true}"#.utf8)
                .write(to: SessionStore.url(for: "0000000c"))
            // Truncated mid-object.
            try Data(#"{"version":1,"id":"0000000d","tran"#.utf8)
                .write(to: SessionStore.url(for: "0000000d"))

            let listed = try SessionStore.list()
            #expect(listed.count == 1)
            #expect(listed.first?.id == "0000000a")
        }
    }

    @Test func listIgnoresNonJSONFiles() throws {
        try withTempStore {
            try SessionStore.save(record(id: "0000000e"))
            try Data("scratch".utf8)
                .write(to: SessionStore.root.appending(path: "notes.txt"))

            try #expect(SessionStore.list().count == 1)
        }
    }

    // MARK: - Titles

    @Test func shortTitlesArePreservedVerbatim() {
        #expect(ConversationRecord.title(from: "what is swift") == "what is swift")
    }

    @Test func titlesCollapseToASingleLine() {
        let title = ConversationRecord.title(from: "first line\nsecond line\n\tthird")
        #expect(title == "first line second line third")
        #expect(!title.contains("\n"))
    }

    @Test func longTitlesAreTruncatedToTheLimit() {
        let prompt = String(repeating: "word ", count: 100)
        let title = ConversationRecord.title(from: prompt)
        #expect(title.count <= 61)  // 60 characters plus the ellipsis
        #expect(title.hasSuffix("\u{2026}"))
    }

    @Test func aSingleLongTokenStillProducesATitle() {
        let title = ConversationRecord.title(from: String(repeating: "x", count: 200))
        #expect(title == String(repeating: "x", count: 60) + "\u{2026}")
    }

    @Test func titleLimitIsHonoured() {
        let title = ConversationRecord.title(from: "abcdefghijklmnopqrstuvwxyz", limit: 10)
        #expect(title.count <= 11)
        #expect(title.hasPrefix("abcdefghij"))
    }

    @Test func emptyPromptProducesEmptyTitle() {
        #expect(ConversationRecord.title(from: "   \n  ") == "")
    }

    // MARK: - Trimming
    //
    // These exercise the injected-counter overload, so no model call is made and Apple Intelligence
    // need not be enabled. One token per entry keeps the arithmetic obvious.

    private func oneTokenPerEntry(_ entries: [Transcript.Entry]) async -> Int { entries.count }

    @Test func trimKeepsEverythingWhenItAlreadyFits() async {
        let entries = [instructionsEntry("be brief"), promptEntry("a"), promptEntry("b")]
        let kept = await SessionStore.trim(entries: entries, budget: 10, count: oneTokenPerEntry)
        #expect(kept == entries)
    }

    @Test func trimDropsTheOldestEntriesFirst() async {
        let entries = [promptEntry("a"), promptEntry("b"), promptEntry("c"), promptEntry("d")]
        let kept = await SessionStore.trim(entries: entries, budget: 2, count: oneTokenPerEntry)
        #expect(texts(of: kept) == ["c", "d"])
    }

    @Test func trimAlwaysPreservesLeadingInstructions() async {
        let instructions = instructionsEntry("you are a helpful assistant")
        let entries = [instructions, promptEntry("a"), promptEntry("b"), promptEntry("c")]

        let kept = await SessionStore.trim(entries: entries, budget: 2, count: oneTokenPerEntry)
        #expect(kept.count == 2)
        if case .instructions = kept[0] {} else {
            Issue.record("leading instructions entry was dropped")
        }
        #expect(text(of: kept[0]) == "you are a helpful assistant")
        #expect(text(of: kept[1]) == "c")
    }

    @Test func trimReturnsInstructionsAloneWhenTheBudgetIsExhausted() async {
        let instructions = instructionsEntry("system")
        let entries = [instructions, promptEntry("a"), promptEntry("b")]
        // Budget 0 cannot fit even the instructions; it is still returned rather than an empty
        // transcript, so the caller surfaces a real context-window error.
        let kept = await SessionStore.trim(entries: entries, budget: 0, count: oneTokenPerEntry)
        #expect(kept.count == 1)
        if case .instructions = kept[0] {} else {
            Issue.record("expected the pinned instructions entry")
        }
    }

    @Test func trimDropsEverythingWhenThereAreNoInstructionsAndNoBudget() async {
        let entries = [promptEntry("a"), promptEntry("b")]
        let kept = await SessionStore.trim(entries: entries, budget: 0, count: oneTokenPerEntry)
        #expect(kept.isEmpty)
    }

    @Test func trimHandlesAnEmptyTranscript() async {
        let kept = await SessionStore.trim(entries: [], budget: 100, count: oneTokenPerEntry)
        #expect(kept.isEmpty)
    }

    @Test func trimOnlyPinsInstructionsInTheLeadingPosition() async {
        // An instructions entry that is not first is ordinary history and may be dropped.
        let entries = [promptEntry("a"), instructionsEntry("late"), promptEntry("c")]
        let kept = await SessionStore.trim(entries: entries, budget: 1, count: oneTokenPerEntry)
        #expect(texts(of: kept) == ["c"])
    }

    @Test func trimUsesTheRealCostFunction() async {
        // A weighted counter proves the loop re-measures rather than assuming uniform entry cost.
        let entries = [promptEntry("a"), promptEntry("bbbbbbbbbb"), promptEntry("c")]
        let byLength: ([Transcript.Entry]) async -> Int = { entries in
            entries.reduce(0) { total, entry in total + String(describing: entry).count }
        }
        let all = await byLength(entries)
        let kept = await SessionStore.trim(entries: entries, budget: all - 1, count: byLength)
        #expect(texts(of: kept) == ["bbbbbbbbbb", "c"])
    }

    // MARK: - Estimation fallback

    @Test func tokenEstimateGrowsWithContentAndIsNeverZero() {
        let small = SessionStore.estimatedTokens(for: promptEntry("hi"))
        let large = SessionStore.estimatedTokens(for: promptEntry(String(repeating: "word ", count: 200)))
        #expect(small >= 1)
        #expect(large > small)
    }

    @Test func tokenEstimateOverASequenceSumsItsEntries() {
        let entries = [promptEntry("alpha"), promptEntry("beta")]
        let total = SessionStore.estimatedTokens(for: entries)
        let parts = entries.reduce(0) { $0 + SessionStore.estimatedTokens(for: $1) }
        #expect(total == parts)
    }
}
