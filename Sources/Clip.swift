import CoreGraphics
import Foundation

/// Something other than a picture that was copied: text, a link, a colour or files.
struct Clip: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case text, link, color, files }

    let id: UUID
    var date: Date
    var kind: Kind
    /// What the list shows: the start of the text on one line, or the files' names.
    var title: String
    var files: [CopiedFile] = []
    /// The place among the pinned items, smallest first. Nil when the item isn't pinned.
    var pin: Double?
    /// Nil when nobody knows, as for clips saved before this was recorded.
    var source: CopySource?

    /// The title as a row shows it: a link goes without the start that nearly all links share.
    var rowTitle: String { kind == .link ? title.replacing(/^https?:\/\//.ignoresCase(), with: "") : title }

    /// The start of a text on one line. Empty when there is nothing to see in it.
    static func title(of text: String) -> String {
        // More than enough for a row, also when most of it is spaces, without going through all of a long text. Counted in
        // scalars, as a single character can have any number of accents.
        let start = String(text.unicodeScalars.drop { $0.properties.isWhitespace }.prefix(3000))
        var line = start.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // An object replacement character stands for a picture in the text.
        line.unicodeScalars.removeAll { $0.properties.generalCategory == .control || $0 == "\u{FFFC}" }
        return line.count > 300 ? line.prefix(300) + "…" : line
    }

    /// The first file's name, and how many more there are.
    static func title(of files: [CopiedFile]) -> String {
        (files.first?.name ?? "") + (files.count > 1 ? " and \(files.count - 1) more" : "")
    }
}

/// Where a copied file is. Inkpluck keeps this, never the file itself.
struct CopiedFile: Codable, Equatable, Sendable {
    var name: String
    var path: String
    var isFolder = false
    var byteCount: Int64?
    /// The type identifier, such as com.adobe.pdf.
    var type: String?
    /// Keeps access to the file after a restart, also when it has been moved or renamed. The list does without it, as only
    /// ClipStore needs it.
    var bookmark: Data?

    var isPDF: Bool { type == "com.adobe.pdf" }
}

/// What a copy held, read from the clipboard.
enum ClipCapture: Sendable {
    case text(String, rtf: Data? = nil, html: Data? = nil)
    case files([URL])
}

/// A copied file as it is now. Reading the file takes startAccessingSecurityScopedResource on its address.
enum FileState: Equatable, Sendable {
    case available(URL)
    /// The file is in iCloud and not on this Mac yet.
    case inCloud(URL)
    /// Deleted, in the Trash, or on a disk that isn't connected.
    case missing

    var url: URL? {
        switch self {
        case .available(let url), .inCloud(let url): url
        case .missing: nil
        }
    }
}

/// One row of the list: a picture from the image history, or a clip.
enum ClipboardItem: Identifiable, Sendable {
    case image(HistoryEntry)
    case clip(Clip)

    var id: UUID {
        switch self {
        case .image(let entry): entry.id
        case .clip(let clip): clip.id
        }
    }
    var date: Date {
        switch self {
        case .image(let entry): entry.date
        case .clip(let clip): clip.date
        }
    }
    var pin: Double? {
        switch self {
        case .image(let entry): entry.pin
        case .clip(let clip): clip.pin
        }
    }
    var source: CopySource? {
        switch self {
        case .image(let entry): entry.source
        case .clip(let clip): clip.source
        }
    }
    var isImage: Bool { if case .image = self { true } else { false } }
    var clip: Clip? { if case .clip(let clip) = self { clip } else { nil } }
    /// One copied PDF. It opens in the reader, page by page.
    var isPDF: Bool { clip.map { $0.kind == .files && $0.files.count == 1 && $0.files[0].isPDF } ?? false }
}
