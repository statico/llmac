import ArgumentParser
import Foundation
import FoundationModels

struct Models: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "models",
        abstract: "List available model configurations.",
        discussion: """
            Apple exposes one on-device model with no enumeration API. These four entries are the
            distinct useCase/guardrails configurations the framework supports.
            """)

    func run() async throws {
        let width = ModelCatalog.entries.map(\.name.count).max() ?? 0
        for entry in ModelCatalog.entries {
            let marker = entry.name == ModelCatalog.defaultName ? "*" : " "
            let name = entry.name.padding(toLength: width, withPad: " ", startingAt: 0)
            TerminalOut.writeLine("\(marker) \(name)  \(entry.detail)")
        }

        let model = SystemLanguageModel.default
        do {
            try LlmacError.checkAvailability(model)
            TerminalOut.writeLine("\nAvailable. Context window: \(model.contextSize) tokens.")
        } catch {
            TerminalOut.writeLine("\nUnavailable: \(LlmacError.describe(error))")
        }
    }
}
