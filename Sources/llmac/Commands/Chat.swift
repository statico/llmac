import ArgumentParser
import Foundation

struct Chat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat",
        abstract: "Interactive REPL.",
        discussion: """
            Commands inside the REPL:

              .exit / .quit    leave (ctrl-d also works)
              .new             start a fresh conversation
              .id              print the current conversation id
            """)

    @OptionGroup var options: ModelOptions

    @Flag(name: [.customShort("c"), .long], help: "Continue the most recent conversation.")
    var continueLast = false

    @Option(name: .long, help: "Resume a specific conversation by id.")
    var cid: String?

    func run() async throws {
        var record = try Runner.resolveRecord(continueLast: continueLast, id: cid)
        if let record {
            TerminalOut.writeLine("resuming \(record.id): \(record.title)")
        }
        TerminalOut.writeLine("llmac chat — .exit to quit")

        while true {
            TerminalOut.write("> ")
            guard let line = readLine(strippingNewline: true) else {
                TerminalOut.write("\n")
                break
            }
            let input = line.trimmingCharacters(in: .whitespaces)
            if input.isEmpty { continue }

            switch input {
            case ".exit", ".quit":
                return
            case ".new":
                record = nil
                TerminalOut.writeLine("started a new conversation")
                continue
            case ".id":
                TerminalOut.writeLine(record?.id ?? "(unsaved — send a message first)")
                continue
            default:
                break
            }

            let runner = Runner(
                modelName: record?.model ?? options.model,
                instructions: options.system,
                record: record)
            do {
                _ = try await runner.run(prompt: input, stream: true)
                // Reload so the next turn carries this one's transcript. A failed turn leaves the
                // previous record in place rather than dropping the conversation.
                record = try? SessionStore.loadLast()
            } catch {
                TerminalOut.writeLine("error: \(LlmacError.describe(error))")
            }
        }
    }
}
