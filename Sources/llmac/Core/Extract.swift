import Foundation

/// Pulls code out of a model response for `-x`.
///
/// The shell `cmd` helper this replaces simply deleted every line beginning with a fence marker,
/// which corrupts any answer containing a nested fence, an indented fence, or prose around the
/// block. This does a small CommonMark-shaped scan instead: find the first fenced block, honour
/// the fence character and length, and return its contents verbatim.
enum Extract {

    /// Returns the contents of the first fenced code block, or the trimmed response when the
    /// model answered without a fence at all.
    static func code(from response: String) -> String {
        let lines = splitLines(response)

        guard let open = lines.indices.lazy.compactMap({ index -> (Int, Fence)? in
            guard let fence = Fence(opening: lines[index]) else { return nil }
            return (index, fence)
        }).first else {
            return response.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let (openIndex, fence) = open

        // An unclosed fence means the model ran out of tokens mid-block; everything that follows
        // is still the code the user asked for, so take it to the end rather than returning "".
        var endIndex = lines.count
        var index = openIndex + 1
        while index < lines.count {
            if fence.closes(lines[index]) {
                endIndex = index
                break
            }
            index += 1
        }

        let body = lines[(openIndex + 1)..<endIndex].map { fence.stripIndent(from: $0) }
        return trimBlankEdges(body).joined(separator: "\n")
    }

    // MARK: - Fences

    private struct Fence {
        let marker: Character  // "`" or "~"
        let length: Int
        let indent: Int

        /// Parses `line` as an opening fence: up to three spaces of indent, three or more
        /// backticks or tildes, then an optional info string (the language tag), which is
        /// discarded. A backtick fence may not carry backticks in its info string — that rule is
        /// what keeps `` `inline` `` spans from being mistaken for block openers.
        init?(opening line: Substring) {
            var rest = Substring(line)
            var indent = 0
            while let first = rest.first, first == " ", indent < 3 {
                indent += 1
                rest = rest.dropFirst()
            }
            guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
            let run = rest.prefix { $0 == marker }
            guard run.count >= 3 else { return nil }
            let info = rest.dropFirst(run.count)
            if marker == "`" && info.contains("`") { return nil }

            self.marker = marker
            self.length = run.count
            self.indent = indent
        }

        /// A closing fence is the same character, at least as long as the opener, and followed by
        /// nothing but whitespace. A longer run still closes, so ```` ```` ```` closes ``` ``` ````.
        func closes(_ line: Substring) -> Bool {
            var rest = Substring(line)
            var seen = 0
            while let first = rest.first, first == " ", seen < 3 {
                seen += 1
                rest = rest.dropFirst()
            }
            let run = rest.prefix { $0 == marker }
            guard run.count >= length else { return false }
            return rest.dropFirst(run.count).allSatisfy { $0 == " " || $0 == "\t" }
        }

        /// Removes only as much leading space as the opening fence itself was indented, so code
        /// indented relative to the fence keeps its shape.
        func stripIndent(from line: Substring) -> Substring {
            var rest = line
            var removed = 0
            while removed < indent, rest.first == " " {
                rest = rest.dropFirst()
                removed += 1
            }
            return rest
        }
    }

    // MARK: - Line helpers

    /// Splits on line breaks after folding CRLF away. This cannot be done with
    /// `split(separator: "\n")` alone: `"\r\n"` is a *single* `Character` in Swift, so a
    /// grapheme-wise split never sees the newline inside it and CRLF input comes back as one
    /// undivided line.
    private static func splitLines(_ text: String) -> [Substring] {
        var normalized = ""
        normalized.reserveCapacity(text.count)
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                normalized.unicodeScalars.append("\n")  // lone CR is still a line break
            } else if scalar == "\n" && previousWasCR {
                // already emitted for the CR half of this CRLF pair
            } else {
                normalized.unicodeScalars.append(scalar)
            }
            previousWasCR = scalar == "\r"
        }
        return normalized.split(separator: "\n", omittingEmptySubsequences: false)
    }

    /// Drops blank lines at both ends while leaving interior blank lines and all indentation
    /// untouched.
    private static func trimBlankEdges(_ lines: [Substring]) -> ArraySlice<Substring> {
        var lines = lines[...]
        while let first = lines.first, first.allSatisfy({ $0 == " " || $0 == "\t" }) {
            lines = lines.dropFirst()
        }
        while let last = lines.last, last.allSatisfy({ $0 == " " || $0 == "\t" }) {
            lines = lines.dropLast()
        }
        return lines
    }
}
