import FoundationModels

/// The Foundation Models framework exposes no enumeration API, so the catalog is hardcoded.
/// `UseCase` x `Guardrails` yields four genuinely distinct configurations.
///
/// Adapters are deliberately excluded: the adapter training toolkit's final release (26.0.0) is
/// incompatible with OS 27+, and the symbols are gone from the 27 index.
enum ModelCatalog {
    struct Entry {
        let name: String
        let detail: String
        let useCase: SystemLanguageModel.UseCase
        let permissive: Bool
    }

    static let entries: [Entry] = [
        Entry(
            name: "default",
            detail: "General purpose, standard guardrails",
            useCase: .general,
            permissive: false),
        Entry(
            name: "default-permissive",
            detail: "General purpose, permissive content transformations",
            useCase: .general,
            permissive: true),
        Entry(
            name: "content-tagging",
            detail: "Tag/label extraction, standard guardrails",
            useCase: .contentTagging,
            permissive: false),
        Entry(
            name: "content-tagging-permissive",
            detail: "Tag/label extraction, permissive content transformations",
            useCase: .contentTagging,
            permissive: true),
    ]

    static let defaultName = "default"

    static func entry(named name: String) throws -> Entry {
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw LlmacError.unknownModel(name, available: entries.map(\.name))
        }
        return entry
    }

    static func model(named name: String) throws -> SystemLanguageModel {
        let entry = try entry(named: name)
        // `.default` is the shared singleton and is cheaper than constructing an equivalent
        // configuration, so prefer it when the request matches.
        if entry.useCase == .general && !entry.permissive {
            return SystemLanguageModel.default
        }
        return SystemLanguageModel(
            useCase: entry.useCase,
            guardrails: entry.permissive ? .permissiveContentTransformations : .default)
    }
}
