import Foundation

/// Converts the framework's cumulative snapshots into incremental deltas.
///
/// `LanguageModelSession.streamResponse` yields the *entire* response so far on every tick, not
/// the newly generated fragment. Printing each snapshot directly renders the answer O(n²) times
/// and is the single most common mistake made against this API, so every streaming path in
/// `llmac` — the CLI, the REPL, and the SSE server — funnels through this type instead of
/// touching snapshots by hand.
struct SnapshotDiffer {

    /// Everything handed back to the caller so far.
    private(set) var emitted: String = ""

    init() {}

    /// Returns only the text appended since the previous snapshot.
    ///
    /// The comparison is done on `String`, whose prefix and count semantics are grapheme-cluster
    /// based, so a delta boundary can never land inside an emoji, a flag, a skin-tone sequence, or
    /// a base character plus its combining marks. Diffing on `utf8` or `utf16` offsets would split
    /// those and emit mojibake to the terminal.
    ///
    /// When a snapshot is *not* an extension of the previous one — partial structured generation
    /// can revise text it already produced — there is no correct incremental patch, because bytes
    /// already written to a pipe or a terminal cannot be recalled. The differ then re-emits the
    /// full new snapshot and rebases onto it, so the stream stays a superset of the truth and
    /// subsequent deltas are correct again.
    mutating func delta(for snapshot: String) -> String {
        if snapshot == emitted { return "" }

        if snapshot.hasPrefix(emitted) {
            let appended = String(snapshot.dropFirst(emitted.count))
            emitted = snapshot
            return appended
        }

        emitted = snapshot
        return snapshot
    }

    /// Forgets all history, for reuse across turns in the REPL.
    mutating func reset() {
        emitted = ""
    }
}

/// Writes streamed output straight to stdout.
///
/// Goes through `FileHandle` rather than `print`, because stdio buffers by block when stdout is a
/// pipe, which would hold a whole streamed response until the process exits.
enum TerminalOut {

    static func write(_ s: String) {
        guard !s.isEmpty else { return }
        FileHandle.standardOutput.write(Data(s.utf8))
    }

    static func writeLine(_ s: String) {
        write(s + "\n")
    }
}
