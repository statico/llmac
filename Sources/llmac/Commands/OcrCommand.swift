import ArgumentParser
import Foundation

struct Ocr: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ocr",
        abstract: "Recognize text in an image and print it.",
        discussion: """
            Reads the clipboard when no file is given, so a cmd-ctrl-shift-4 screenshot can be sent
            straight through:

              llmac ocr
              llmac ocr screenshot.png
              llmac ocr - < screenshot.png
              llmac ocr | llmac "summarize this"

            The model itself cannot accept images until macOS 27; this is Vision text recognition,
            which composes through a pipe instead.
            """)

    @Argument(help: "Image file, or '-' for stdin. Omit to read the clipboard.")
    var file: String?

    @Flag(name: .long, help: "Trade accuracy for speed.")
    var fast = false

    @Option(
        name: .long,
        parsing: .upToNextOption,
        help: "Recognition languages as BCP-47 tags, e.g. en-US ja-JP.")
    var languages: [String] = []

    func run() async throws {
        let text: String
        switch file {
        case .none:
            text = try await OCR.text(
                from: Clipboard.imageData(), fast: fast, languages: languages)
        case "-":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            text = try await OCR.text(from: data, fast: fast, languages: languages, source: "stdin")
        case .some(let path):
            text = try await OCR.text(fromFile: path, fast: fast, languages: languages)
        }
        TerminalOut.writeLine(text)
    }
}
