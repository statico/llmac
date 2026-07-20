import ArgumentParser
import Foundation

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Serve an OpenAI-compatible API on localhost.",
        discussion: """
            Implements GET /v1/models and POST /v1/chat/completions, streaming and non-streaming:

              llmac serve --port 8080
              curl localhost:8080/v1/chat/completions -d '{"model":"default","messages":[...]}'

            Binds to 127.0.0.1 by default. The model has no authentication and a 4096-token context
            window; do not expose it to a network you do not control.
            """)

    @Option(name: .shortAndLong, help: "Port to listen on.")
    var port: UInt16 = 8080

    @Option(name: .long, help: "Address to bind.")
    var host: String = "127.0.0.1"

    @Option(name: .shortAndLong, help: "Model used when a request omits one.")
    var model: String = ModelCatalog.defaultName

    func run() async throws {
        // Fail before binding if the model name is bad, rather than at first request.
        _ = try ModelCatalog.entry(named: model)
        // Server.run() announces the bound address itself.
        try await Server(host: host, port: port, defaultModel: model).run()
    }
}
