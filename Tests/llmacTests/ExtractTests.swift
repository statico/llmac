import Testing

@testable import llmac

@Suite("Extract")
struct ExtractTests {

    @Test("takes the contents of a plain fenced block")
    func fenced() {
        let response = """
            Here you go:

            ```
            ls -la
            ```

            Hope that helps!
            """
        #expect(Extract.code(from: response) == "ls -la")
    }

    @Test("strips the language tag on the opening fence")
    func languageTag() {
        let response = """
            ```swift
            print("hi")
            ```
            """
        #expect(Extract.code(from: response) == "print(\"hi\")")
    }

    @Test("strips a language tag carrying attributes")
    func languageTagWithAttributes() {
        let response = """
            ```bash title="run.sh"
            echo hi
            ```
            """
        #expect(Extract.code(from: response) == "echo hi")
    }

    @Test("returns the trimmed response when there is no fence")
    func unfenced() {
        #expect(Extract.code(from: "  \n git status \n\n ") == "git status")
    }

    @Test("takes everything after an unclosed fence")
    func unclosed() {
        let response = """
            ```python
            def f():
                return 1
            """
        #expect(Extract.code(from: response) == "def f():\n    return 1")
    }

    @Test("handles tilde fences")
    func tildeFence() {
        let response = """
            ~~~js
            console.log(1)
            ~~~
            trailing prose
            """
        #expect(Extract.code(from: response) == "console.log(1)")
    }

    @Test("a tilde fence may contain backtick fences verbatim")
    func tildeFenceHoldingBackticks() {
        let response = """
            ~~~markdown
            ```
            nested
            ```
            ~~~
            """
        #expect(Extract.code(from: response) == "```\nnested\n```")
    }

    @Test("a longer fence lets shorter fences through untouched")
    func longFence() {
        let response = """
            ````markdown
            ```swift
            let x = 1
            ```
            ````
            """
        #expect(Extract.code(from: response) == "```swift\nlet x = 1\n```")
    }

    @Test("prefers the first block when several are present")
    func multipleBlocks() {
        let response = """
            First:

            ```
            one
            ```

            Second:

            ```
            two
            ```
            """
        #expect(Extract.code(from: response) == "one")
    }

    @Test("preserves interior indentation and blank lines exactly")
    func preservesShape() {
        let response = """
            ```swift
            func f() {
                if x {
                    g()
                }

                return
            }
            ```
            """
        let expected = """
            func f() {
                if x {
                    g()
                }

                return
            }
            """
        #expect(Extract.code(from: response) == expected)
    }

    @Test("drops blank lines at the edges of a block")
    func trimsBlankEdges() {
        let response = "```\n\n  \nkeep me\n\n\n```"
        #expect(Extract.code(from: response) == "keep me")
    }

    @Test("an indented fence removes only its own indentation")
    func indentedFence() {
        let response = """
            prose
              ```
              outer
                inner
              ```
            """
        #expect(Extract.code(from: response) == "outer\n  inner")
    }

    @Test("inline backtick spans do not open a block")
    func inlineSpansIgnored() {
        #expect(Extract.code(from: "use `ls` or ``x`` today") == "use `ls` or ``x`` today")
    }

    @Test("an empty block yields an empty string")
    func emptyBlock() {
        #expect(Extract.code(from: "```\n```") == "")
    }

    @Test("an empty response yields an empty string")
    func emptyResponse() {
        #expect(Extract.code(from: "") == "")
        #expect(Extract.code(from: "   \n  ") == "")
    }

    @Test("carriage returns are not left dangling on extracted lines")
    func crlf() {
        #expect(Extract.code(from: "```sh\r\necho hi\r\n```\r\n") == "echo hi")
    }

    @Test("multi-byte content survives extraction intact")
    func unicodeBody() {
        #expect(Extract.code(from: "```\necho \"héllo 👨‍👩‍👧 🇺🇸\"\n```") == "echo \"héllo 👨‍👩‍👧 🇺🇸\"")
    }
}
