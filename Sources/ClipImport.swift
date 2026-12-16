import AppKit
import UniformTypeIdentifiers

/// Reads a copied text or copied files from the clipboard. ImageImport reads the pictures.
enum ClipImport {
    private static let textLimit = 10 * 1024 * 1024
    private static let formattingLimit = 4 * 1024 * 1024

    @MainActor
    static func capture(from pasteboard: NSPasteboard) -> ClipCapture? {
        guard !ImageImport.isPrivate(pasteboard) else { return nil }
        let capture = (pasteboard.types ?? []).contains(.fileURL) ? files(on: pasteboard) : text(on: pasteboard)
        // The mark can also arrive while the contents are read.
        return ImageImport.isPrivate(pasteboard) ? nil : capture
    }

    /// Copied picture files become pictures, so only the others are returned.
    @MainActor
    private static func files(on pasteboard: NSPasteboard) -> ClipCapture? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let pictures = Set(ImageImport.historyInputs(from: pasteboard, limit: .max).inputs.compactMap { input in
            if case .file(let url) = input { url.path } else { nil }
        })
        let files = urls.filter { !pictures.contains($0.path) }
        return files.isEmpty ? nil : .files(files)
    }

    @MainActor
    private static func text(on pasteboard: NSPasteboard) -> ClipCapture? {
        let start = ContinuousClock.now
        let items = (pasteboard.pasteboardItems ?? []).compactMap { item in
            (item.string(forType: .string) ?? item.string(forType: .URL)).flatMap { $0.isEmpty ? nil : (item: item, text: $0) }
        }
        // The app that copied can take its time to produce each format, and Inkpluck waits for it. One wait is enough.
        let isSlow = start.duration(to: .now) > .milliseconds(500)
        let text = items.map(\.text).joined(separator: "\n")
        guard text.utf8.count <= textLimit, !Clip.title(of: text).isEmpty else { return nil }
        // Browsers put a copied picture's address or file name beside it. The picture is what was copied.
        if namesPicture(text), ImageImport.historyInputs(from: pasteboard, limit: 0).skipped > 0 { return nil }
        func formatting(_ type: NSPasteboard.PasteboardType) -> Data? {
            // The formatting of one of several texts would leave out the others.
            guard items.count == 1, !isSlow, let data = items[0].item.data(forType: type) else { return nil }
            return data.isEmpty || data.count > formattingLimit ? nil : data
        }
        return .text(text, rtf: formatting(.rtf), html: formatting(.html))
    }

    private static func namesPicture(_ text: String) -> Bool {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains(where: \.isNewline) else { return false }
        if ClipKind.webAddress(name) != nil || ["data:", "blob:", "file:"].contains(name.prefix(5).lowercased()) { return true }
        return UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true
    }
}
