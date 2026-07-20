import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Vision text recognition over image bytes.
///
/// Uses the modern `RecognizeTextRequest` (macOS 15+), which is async/await based and generic
/// over its observation type, rather than the deprecated `VNRecognizeTextRequest` +
/// `VNImageRequestHandler` pair.
enum OCR {
    /// Recognizes text in raw image bytes (PNG, TIFF, JPEG — anything ImageIO decodes).
    ///
    /// - Parameters:
    ///   - data: encoded image bytes.
    ///   - fast: selects `.fast` over the default `.accurate` recognition level.
    ///   - languages: BCP-47 tags; when non-empty, pins recognition to those languages.
    ///   - source: label used in the error when the bytes are not a decodable image.
    /// - Returns: recognized lines joined by newlines, in Vision's reading order.
    static func text(
        from data: Data, fast: Bool = false, languages: [String] = [], source: String = "clipboard"
    ) async throws -> String {
        guard let image = decode(data) else {
            throw LlmacError.unreadableImage(source)
        }
        return try await recognize(image, fast: fast, languages: languages)
    }

    /// Recognizes text in an image file on disk.
    static func text(
        fromFile path: String, fast: Bool = false, languages: [String] = []
    ) async throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw LlmacError.unreadableImage(path)
        }
        return try await text(from: data, fast: fast, languages: languages, source: path)
    }

    // MARK: - Internals

    /// Decoding up front (rather than handing `Data` straight to Vision) is what lets us report
    /// `.unreadableImage` for non-image input instead of surfacing an opaque Vision error.
    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func recognize(
        _ image: CGImage, fast: Bool, languages: [String]
    ) async throws -> String {
        var request = RecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        if !languages.isEmpty {
            // Pinning languages only takes effect with auto-detection off.
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
        }

        let observations = try await request.perform(on: image)
        return
            observations
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
