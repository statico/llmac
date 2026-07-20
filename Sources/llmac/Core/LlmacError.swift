import Foundation
import FoundationModels

/// Every user-facing failure funnels through here so messages stay actionable and exit codes
/// stay non-zero.
enum LlmacError: Error, CustomStringConvertible {
    case unknownModel(String, available: [String])
    case modelUnavailable(String)
    case noConversations
    case unknownConversation(String)
    case noImageOnClipboard
    case noTextOnClipboard
    case unreadableImage(String)
    case noPrompt
    case generation(String)

    var description: String {
        switch self {
        case .unknownModel(let name, let available):
            return "unknown model '\(name)'. available: \(available.joined(separator: ", "))"
        case .modelUnavailable(let reason):
            return reason
        case .noConversations:
            return "no stored conversations yet"
        case .unknownConversation(let id):
            return "no conversation with id '\(id)'"
        case .noImageOnClipboard:
            return "clipboard holds no image (copy a screenshot with cmd-ctrl-shift-4)"
        case .noTextOnClipboard:
            return "clipboard holds no text"
        case .unreadableImage(let path):
            return "could not read an image from '\(path)'"
        case .noPrompt:
            return "no prompt given (pass one as an argument, pipe stdin, or use --paste)"
        case .generation(let message):
            return message
        }
    }

    /// Translates model availability into something a user can act on.
    static func checkAvailability(_ model: SystemLanguageModel) throws {
        switch model.availability {
        case .available:
            return
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled:
                throw LlmacError.modelUnavailable(
                    "Apple Intelligence is off. Enable it in System Settings > Apple Intelligence & Siri.")
            case .deviceNotEligible:
                throw LlmacError.modelUnavailable(
                    "this device is not eligible for Apple Intelligence.")
            case .modelNotReady:
                throw LlmacError.modelUnavailable(
                    "the model is still downloading. Try again shortly.")
            @unknown default:
                throw LlmacError.modelUnavailable("the model is unavailable.")
            }
        @unknown default:
            throw LlmacError.modelUnavailable("the model is unavailable.")
        }
    }

    /// Rewrites framework errors into guidance rather than raw enum names.
    static func describe(_ error: Error) -> String {
        if let error = error as? LlmacError { return error.description }
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize:
                return
                    "context window full (4096 tokens). Start a fresh conversation, or drop --continue."
            case .guardrailViolation:
                return
                    "the model's safety guardrails blocked this. Try -m default-permissive."
            case .rateLimited:
                return "the model is rate limited. Try again shortly."
            case .assetsUnavailable:
                return "model assets are unavailable. Check Apple Intelligence is enabled."
            default:
                return "generation failed: \(error.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}
