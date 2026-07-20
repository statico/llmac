import ArgumentParser
import Foundation

// Deliberately not named main.swift: a file with that name gets top-level-code semantics and
// cannot host an @main type.
@main
struct Llmac: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "llmac",
        abstract: "Apple's on-device Foundation Models, from the command line.",
        discussion: """
            Run a prompt directly:

              llmac "why is the sky blue"
              cat error.log | llmac "what went wrong here"
              llmac -c "and how do I fix it"

            Prompts come from the argument, from piped stdin, or from the clipboard with --paste.
            When both an argument and stdin are present, stdin is appended as context.
            """,
        version: "0.1.0",
        subcommands: [Prompt.self, Models.self, Chat.self, Logs.self, Ocr.self, Serve.self, ShellInit.self],
        defaultSubcommand: Prompt.self)
}

/// Flags shared by the one-shot and REPL paths.
struct ModelOptions: ParsableArguments {
    @Option(name: .shortAndLong, help: "Model configuration (see `llmac models`).")
    var model: String = ModelCatalog.defaultName

    @Option(name: .shortAndLong, help: "System prompt.")
    var system: String?
}

enum Input {
    /// Collects a prompt from the argument, piped stdin, and/or the clipboard.
    ///
    /// stdin is appended rather than replacing the argument so `cat file | llmac "summarize"`
    /// works the way people expect.
    static func prompt(argument: [String], paste: Bool) throws -> String {
        var parts: [String] = []
        let joined = argument.joined(separator: " ")
        if !joined.isEmpty { parts.append(joined) }
        if paste { parts.append(try Clipboard.text()) }
        if let piped = pipedStdin() { parts.append(piped) }

        let prompt = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw LlmacError.noPrompt }
        return prompt
    }

    /// Reads stdin only when it is a pipe or file — never when it is a terminal, which would
    /// otherwise hang waiting for a human to type.
    static func pipedStdin() -> String? {
        guard isatty(FileHandle.standardInput.fileDescriptor) == 0 else { return nil }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
