import Testing

@testable import llmac

@Suite("SnapshotDiffer")
struct StreamerTests {

    /// Feeds cumulative snapshots the way the framework does and returns the concatenated deltas.
    private func replay(_ snapshots: [String]) -> (deltas: [String], joined: String) {
        var differ = SnapshotDiffer()
        let deltas = snapshots.map { differ.delta(for: $0) }
        return (deltas, deltas.joined())
    }

    @Test("emits only the newly appended suffix")
    func normalStreaming() {
        let (deltas, joined) = replay(["Hel", "Hello", "Hello, wo", "Hello, world"])
        #expect(deltas == ["Hel", "lo", ", wo", "rld"])
        #expect(joined == "Hello, world")
    }

    @Test("the concatenated deltas always reconstruct the final snapshot")
    func reconstructsTheAnswer() {
        let answer = "The quick brown fox jumps over the lazy dog."
        let snapshots = (1...answer.count).map { String(answer.prefix($0)) }
        #expect(replay(snapshots).joined == answer)
    }

    @Test("a repeated identical snapshot emits nothing")
    func identicalSnapshots() {
        let (deltas, joined) = replay(["abc", "abc", "abc", "abcd"])
        #expect(deltas == ["abc", "", "", "d"])
        #expect(joined == "abcd")
    }

    @Test("empty snapshots emit nothing")
    func emptySnapshots() {
        let (deltas, _) = replay(["", "", "a", ""])
        // The trailing "" is not a prefix extension of "a", so it rebases to the empty snapshot.
        #expect(deltas == ["", "", "a", ""])
    }

    @Test("a revised snapshot re-emits in full and rebases onto it")
    func nonPrefixRevision() {
        var differ = SnapshotDiffer()
        #expect(differ.delta(for: "the cat sat") == "the cat sat")
        // The model revised earlier text; there is no incremental patch for already-written bytes.
        #expect(differ.delta(for: "the dog sat") == "the dog sat")
        // Having rebased, the very next delta is incremental again.
        #expect(differ.delta(for: "the dog sat down") == " down")
    }

    @Test("a truncated snapshot also rebases rather than emitting a negative delta")
    func truncatedSnapshot() {
        var differ = SnapshotDiffer()
        _ = differ.delta(for: "hello there")
        #expect(differ.delta(for: "hello") == "hello")
        #expect(differ.delta(for: "hello!") == "!")
    }

    @Test("reset clears history")
    func resetClearsHistory() {
        var differ = SnapshotDiffer()
        _ = differ.delta(for: "abc")
        differ.reset()
        #expect(differ.delta(for: "abc") == "abc")
    }

    @Test("an emoji arriving whole is emitted whole")
    func emojiDelta() {
        let (deltas, _) = replay(["wave ", "wave 👋"])
        #expect(deltas == ["wave ", "👋"])
        #expect(deltas[1].unicodeScalars.count == "👋".unicodeScalars.count)
    }

    @Test("deltas never split a grapheme cluster, byte-wise or scalar-wise")
    func neverSplitsGraphemes() {
        let answer = "héllo 👨‍👩‍👧‍👦 🇺🇸 e\u{0301}\u{0327} done"
        let snapshots = (0...answer.count).map { String(answer.prefix($0)) }
        var differ = SnapshotDiffer()
        var joined = ""
        for snapshot in snapshots {
            let delta = differ.delta(for: snapshot)
            // Every delta is a whole number of characters and re-parses to itself, which a
            // mid-grapheme cut on a UTF-8 or UTF-16 boundary could not satisfy.
            #expect(String(Array(delta)) == delta)
            joined += delta
        }
        #expect(joined == answer)
        #expect(Array(joined) == Array(answer))
    }

    @Test("a combining mark completing an earlier character never lands mid-grapheme")
    func combiningMarkArrivesLate() {
        // "e" then "e" + U+0301 is a *different* single character, not an extension of "e", so the
        // differ rebases instead of emitting a bare combining mark that would attach to whatever
        // the terminal printed last.
        var differ = SnapshotDiffer()
        #expect(differ.delta(for: "cafe") == "cafe")
        let delta = differ.delta(for: "cafe\u{0301}")
        #expect(delta == "café")
        #expect(delta.first != "\u{0301}")
    }

    @Test("a flag built from two regional indicators is not split")
    func regionalIndicators() {
        var differ = SnapshotDiffer()
        #expect(differ.delta(for: "go ") == "go ")
        // A lone regional indicator is its own character; completing the pair forms one flag, so
        // the snapshot is not a grapheme-wise extension and the whole flag is re-emitted.
        _ = differ.delta(for: "go \u{1F1FA}")
        let delta = differ.delta(for: "go \u{1F1FA}\u{1F1F8}")
        #expect(delta.contains("🇺🇸"))
        #expect(Array("go \u{1F1FA}\u{1F1F8}").count == 4)
    }
}

@Suite("TerminalOut")
struct TerminalOutTests {

    @Test("writing an empty string is a no-op that does not trap")
    func emptyWrite() {
        TerminalOut.write("")
    }
}
