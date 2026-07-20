import AppKit
import Foundation
import UniformTypeIdentifiers

/// `NSPasteboard` reads.
///
/// `NSPasteboard` is a client of the pasteboard server, so it works from a plain CLI with no
/// app bundle and no `NSApplication` — verified by execution, see `OCRTests`.
enum Clipboard {
    /// Image bytes from the clipboard, in priority order:
    ///
    /// 1. Direct image data (`.png`, `.tiff`) — what cmd-ctrl-shift-4 screenshots produce.
    /// 2. A `.fileURL` pointing at an image file — what copying a file in Finder produces.
    static func imageData() throws -> Data {
        let pasteboard = NSPasteboard.general

        // Prefer PNG: screenshots carry both, and PNG is the more compact of the two.
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                return data
            }
        }

        if let url = fileURL(on: pasteboard), let data = try? Data(contentsOf: url) {
            return data
        }

        throw LlmacError.noImageOnClipboard
    }

    /// Plain text from the clipboard.
    static func text() throws -> String {
        guard let string = NSPasteboard.general.string(forType: .string), !string.isEmpty else {
            throw LlmacError.noTextOnClipboard
        }
        return string
    }

    // MARK: - Internals

    /// A file URL on the pasteboard that plausibly names an image, so that copying a text file
    /// in Finder reports "no image" rather than handing Vision a pile of UTF-8.
    private static func fileURL(on pasteboard: NSPasteboard) -> URL? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard
            let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        else { return nil }

        return urls.first { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return type.conforms(to: .image)
        }
    }
}
