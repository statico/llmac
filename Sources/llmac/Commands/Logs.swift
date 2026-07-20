import ArgumentParser
import Foundation

struct Logs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logs",
        abstract: "List stored conversations.")

    @Option(name: .shortAndLong, help: "Maximum number to show.")
    var limit: Int = 20

    @Flag(name: .long, help: "Print the full transcript of the most recent conversation.")
    var show = false

    @Option(name: .long, help: "Print the full transcript of a specific conversation.")
    var cid: String?

    func run() async throws {
        if show || cid != nil {
            let record = try cid.map { try SessionStore.load(id: $0) } ?? SessionStore.loadLast()
            TerminalOut.writeLine("\(record.id)  \(record.model)  \(record.title)\n")
            for entry in record.transcript {
                TerminalOut.writeLine(String(describing: entry))
            }
            return
        }

        let records = try SessionStore.list()
        guard !records.isEmpty else { throw LlmacError.noConversations }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for record in records.prefix(limit) {
            TerminalOut.writeLine(
                "\(record.id)  \(formatter.string(from: record.updated))  \(record.title)")
        }
    }
}
