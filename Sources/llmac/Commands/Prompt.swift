import ArgumentParser
import Foundation

struct Prompt: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prompt",
        abstract: "Run a single prompt (the default command).")

    @OptionGroup var options: ModelOptions

    @Argument(parsing: .captureForPassthrough, help: "The prompt.")
    var text: [String] = []

    @Flag(name: [.customShort("c"), .long], help: "Continue the most recent conversation.")
    var continueLast = false

    @Option(name: .long, help: "Resume a specific conversation by id (see `llmac logs`).")
    var cid: String?

    @Flag(name: [.customShort("x"), .long], help: "Extract code from the response.")
    var extractCode = false

    @Flag(name: [.customShort("p"), .long], help: "Append clipboard contents to the prompt.")
    var paste = false

    @Flag(name: .long, help: "Disable streaming; print the response all at once.")
    var noStream = false

    func run() async throws {
        let prompt = try Input.prompt(argument: text, paste: paste)
        let record = try Runner.resolveRecord(continueLast: continueLast, id: cid)

        // Extraction needs the whole response before it can find a fence, so streaming is
        // suppressed when -x is in play. Piped output is also not a terminal worth animating.
        let stream = !noStream && !extractCode && isatty(FileHandle.standardOutput.fileDescriptor) != 0

        let runner = Runner(
            modelName: record?.model ?? options.model,
            instructions: options.system,
            record: record)
        let answer = try await runner.run(prompt: prompt, stream: stream)

        if extractCode {
            TerminalOut.writeLine(Extract.code(from: answer))
        } else if !stream {
            TerminalOut.writeLine(answer)
        }
    }
}
