import CoreGraphics
import DataDetection
import Foundation

/// A web address in a screenshot and where its button belongs.
struct ImageLink: Equatable, Sendable {
    let url: URL
    /// One rectangle per letter, in image pixels measured from the top left. A QR code has one for the whole code.
    let letters: [CGRect]
    let bounds: CGRect

    init?(url: URL, letters: [CGRect]) {
        self.url = url
        self.letters = letters.filter { !$0.isEmpty && !$0.isInfinite }
        bounds = self.letters.reduce(.null) { $0.union($1) }
        if bounds.isNull { return nil }
    }

    /// Roughly the font size in image pixels. Vision's boxes fit each letter, and an address like x.com has no tall ones.
    var textSize: CGFloat { max(bounds.height, letters.reduce(0) { $0 + $1.width } / CGFloat(letters.count) * 1.7) }

    /// Neighboring letter boxes can share an edge, so a selection has to reach the middle of a letter. These boxes can be
    /// approximate, so a selected ":" may also lie inside a wider one.
    func isTouched(by selection: CGRect) -> Bool {
        bounds.intersects(selection) && letters.contains {
            selection.contains(CGPoint(x: $0.midX, y: $0.midY)) || $0.contains(CGPoint(x: selection.midX, y: selection.midY))
        }
    }
}

/// Every link in one screenshot. Live Text supplies the addresses, and the other readers supply their positions.
struct ImageLinks: Sendable {
    private var placement: LinkPlacement?
    private var letters: [[CGRect]?] = []
    private(set) var placed: [ImageLink] = []

    var needsDocumentLines: Bool { placement != nil }

    init() {}

    /// The fast recognizer's lines place many links at once.
    init(transcript: String, lines: LinkReading) async {
        let matches = await Self.webAddresses(in: transcript)
        guard !matches.isEmpty else { return }
        let placement = LinkPlacement(matches, in: transcript)
        self.placement = placement
        letters = placement.places(in: lines, isAccurate: false)
        placed = links
    }

    /// The document reader is slower and more accurate. It places the rest, corrects mistakes and finds QR codes.
    mutating func complete(with document: DocumentLayout) {
        if let placement { letters = placement.places(letters, correctedBy: document.lines) }
        placed = links + document.codes
    }

    private var links: [ImageLink] {
        zip(placement?.urls ?? [], letters).compactMap { url, letters in letters.flatMap { ImageLink(url: url, letters: $0) } }
    }

    /// Apple decides what is a link. Only web pages get a button, and never an address that carries a name or password.
    static func webAddresses(in text: String) async -> [(url: URL, range: Range<String.Index>)] {
        var found: [(url: URL, range: Range<String.Index>)] = []
        for await match in text.dataDetectorMatches(.link) {
            guard case .link(let link) = match.details, let range = match.range,
                  ["http", "https"].contains(link.url.scheme?.lowercased()), link.url.host()?.isEmpty == false,
                  link.url.user() == nil, link.url.password() == nil else { continue }
            found.append((link.url, range))
        }
        return found
    }

    /// A QR code can hold anything. Accept one only if all of it is a web address.
    static func webAddress(inCode payload: String) async -> URL? {
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = await webAddresses(in: text).first, match.range == text.startIndex..<text.endIndex else { return nil }
        return match.url
    }
}
