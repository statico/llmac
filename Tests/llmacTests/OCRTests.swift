import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import llmac

/// These exercise the real Vision framework against images generated at test time, so they prove
/// the wiring end to end rather than mocking it away.
///
/// Vision needs IOSurface-backed `CVPixelBuffer`s for its input. A seatbelt sandbox that denies
/// IOSurface fails every recognition test with
/// `internalError("... Failed to create CVPixelBuffer ... Format = '420f'")` — that is the
/// environment talking, not a regression here. Run outside such a sandbox.
@Suite("OCR")
struct OCRTests {

    // MARK: - Fixtures

    /// Draws `lines` in a large system font onto a white bitmap and encodes it as PNG.
    static func renderPNG(
        lines: [String], width: Int = 1000, fontSize: CGFloat = 72
    ) throws -> Data {
        let lineHeight = fontSize * 1.6
        let height = max(Int(lineHeight * CGFloat(lines.count) + lineHeight), 1)

        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        for (index, line) in lines.enumerated() {
            let attributed = NSAttributedString(
                string: line,
                attributes: [
                    .font: font,
                    .foregroundColor: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
                ])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            // CoreGraphics' origin is bottom-left, so the first line sits highest.
            context.textPosition = CGPoint(
                x: fontSize * 0.5,
                y: CGFloat(height) - lineHeight * CGFloat(index + 1))
            CTLineDraw(ctLine, context)
        }

        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(
                output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// Loose comparison: OCR is allowed to differ in spacing and case, not in words.
    static func normalize(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }

    // MARK: - Recognition

    @Test("recognizes text rendered into a generated PNG")
    func recognizesGeneratedImage() async throws {
        let data = try Self.renderPNG(lines: ["HELLO WORLD"])
        let text = try await OCR.text(from: data)
        #expect(Self.normalize(text).contains("helloworld"))
    }

    @Test("joins multiple lines with newlines in reading order")
    func joinsLinesInReadingOrder() async throws {
        let data = try Self.renderPNG(lines: ["FIRST LINE", "SECOND LINE", "THIRD LINE"])
        let text = try await OCR.text(from: data)

        let recognized = text.split(separator: "\n").map { Self.normalize(String($0)) }
        #expect(recognized.count == 3)
        #expect(recognized == ["firstline", "secondline", "thirdline"])
    }

    @Test("fast recognition level still reads clear text")
    func fastLevelWorks() async throws {
        let data = try Self.renderPNG(lines: ["QUICK BROWN FOX"])
        let text = try await OCR.text(from: data, fast: true)
        #expect(Self.normalize(text).contains("quickbrownfox"))
    }

    @Test("explicit recognition languages are accepted")
    func explicitLanguages() async throws {
        let data = try Self.renderPNG(lines: ["OPEN THE POD BAY DOORS"])
        let text = try await OCR.text(from: data, languages: ["en-US"])
        #expect(Self.normalize(text).contains("openthepodbaydoors"))
    }

    @Test("an image with no text yields an empty string")
    func blankImageYieldsEmpty() async throws {
        let data = try Self.renderPNG(lines: [])
        let text = try await OCR.text(from: data)
        #expect(text.isEmpty)
    }

    // MARK: - File input

    @Test("reads an image from a file path")
    func readsFromFile() async throws {
        let data = try Self.renderPNG(lines: ["FROM DISK"])
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("llmac-ocr-\(UUID().uuidString).png")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let text = try await OCR.text(fromFile: url.path)
        #expect(Self.normalize(text).contains("fromdisk"))
    }

    // MARK: - Errors

    @Test("non-image bytes throw .unreadableImage")
    func rejectsNonImageData() async throws {
        let data = Data("this is definitely not a PNG".utf8)
        await #expect(throws: LlmacError.self) {
            _ = try await OCR.text(from: data, source: "clipboard")
        }
    }

    @Test("a missing file throws .unreadableImage naming the path")
    func rejectsMissingFile() async throws {
        let path = "/nonexistent/llmac/definitely-not-here.png"
        do {
            _ = try await OCR.text(fromFile: path)
            Issue.record("expected an error")
        } catch let error as LlmacError {
            #expect(error.description.contains(path))
        }
    }

    @Test("a non-image file throws .unreadableImage naming the path")
    func rejectsNonImageFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("llmac-ocr-\(UUID().uuidString).txt")
        try Data("plain text".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            _ = try await OCR.text(fromFile: url.path)
            Issue.record("expected an error")
        } catch let error as LlmacError {
            #expect(error.description.contains(url.path))
        }
    }

    // MARK: - Clipboard

    /// The system pasteboard is a single piece of shared mutable state owned by whoever is at the
    /// keyboard, so these are doubly guarded:
    ///
    /// - Opt-in. Run with `LLMAC_TEST_CLIPBOARD=1 swift test --disable-sandbox`. They clobber the
    ///   real clipboard, so they must never fire during an ordinary run.
    /// - `.serialized`. Left parallel, two of these racing on `clearContents()` crashes the test
    ///   process with SIGSEGV — observed, not theorized.
    @Suite("Clipboard", .serialized)
    struct ClipboardTests {
        static let enabled = ProcessInfo.processInfo.environment["LLMAC_TEST_CLIPBOARD"] == "1"

        @Test("round-trips an image through the real pasteboard", .enabled(if: enabled))
        func imageRoundTrip() async throws {
            let data = try OCRTests.renderPNG(lines: ["CLIPBOARD OCR"])

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            #expect(pasteboard.setData(data, forType: .png))

            let retrieved = try Clipboard.imageData()
            #expect(retrieved == data)

            let text = try await OCR.text(from: retrieved)
            #expect(OCRTests.normalize(text).contains("clipboardocr"))
        }

        @Test("reads a file URL pointing at an image", .enabled(if: enabled))
        func fileURLRoundTrip() async throws {
            let data = try OCRTests.renderPNG(lines: ["FINDER COPY"])
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("llmac-pb-\(UUID().uuidString).png")
            try data.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])

            #expect(try Clipboard.imageData() == data)
        }

        @Test("ignores a file URL that is not an image", .enabled(if: enabled))
        func nonImageFileURLIgnored() throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("llmac-pb-\(UUID().uuidString).txt")
            try Data("plain text".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])

            #expect(throws: LlmacError.self) { _ = try Clipboard.imageData() }
        }

        @Test("round-trips text through the real pasteboard", .enabled(if: enabled))
        func textRoundTrip() throws {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            #expect(pasteboard.setString("hello from llmac", forType: .string))
            #expect(try Clipboard.text() == "hello from llmac")
            // Text alone is not an image.
            #expect(throws: LlmacError.self) { _ = try Clipboard.imageData() }
        }

        @Test("an empty pasteboard reports no image and no text", .enabled(if: enabled))
        func emptyClipboardThrows() throws {
            NSPasteboard.general.clearContents()
            #expect(throws: LlmacError.self) { _ = try Clipboard.imageData() }
            #expect(throws: LlmacError.self) { _ = try Clipboard.text() }
        }
    }
}
