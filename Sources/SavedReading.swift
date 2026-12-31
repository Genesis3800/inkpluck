import Compression
import CoreGraphics
import Foundation

/// The saved form of a document reading. Each image's entry folder keeps one, so reopening an image never reads it again.
/// It is a binary property list compressed with LZFSE. Letter boxes are packed as 32-bit numbers.
struct SavedReading: Codable {
    static let fileName = "reading.lzfse"
    /// Raise this when the format changes. A file from an unknown version is ignored and the image is read again.
    static let currentVersion = 1
    /// Far above the reading of any 16 MP image. A bigger file is damaged, so it is never read.
    static let fileSizeLimit: Int64 = 8 * 1024 * 1024
    /// LZFSE can expand over a thousandfold, so a small damaged file must not fill memory.
    private static let decompressedLimit = 64 * 1024 * 1024

    struct Line: Codable {
        var text: String
        /// Four numbers per character: x, y, width and height. A missing box is stored as four NaNs.
        var boxes: Data
        var bounds: [Double]
        var direction: [Double]
        var wraps: Bool?
        var paragraph: Int
        var selectable: Bool
        var start: Int?
        var dropsHyphen: Bool
    }

    struct Table: Codable {
        var id: String
        var rows: [[String]]
        var bounds: [Double]
        var rowBounds: [Double]
        var columnBounds: [Double]
    }

    struct Link: Codable {
        var url: String
        var letters: Data
    }

    var version: Int
    var width: Double
    var height: Double
    var text: String
    var lines: [Line]
    var tables: [Table]
    var links: [Link]

    /// Only the version, so a file from a newer build can be recognized without understanding the rest.
    private struct Header: Decodable { let version: Int }

    enum Contents {
        case reading(TextReading)
        /// A newer build wrote it. Read the image again, but keep the file.
        case newer
        /// Damaged, or from an older format. Read the image again and replace the file.
        case unusable
    }

    init(_ reading: TextReading) {
        version = Self.currentVersion
        width = reading.size.width
        height = reading.size.height
        text = reading.text
        lines = reading.lines.map { line in
            Line(text: line.text, boxes: Self.pack(line.boxes), bounds: Self.numbers(line.bounds),
                 direction: [line.direction.dx, line.direction.dy], wraps: line.wraps, paragraph: line.paragraph,
                 selectable: line.selectable, start: line.start, dropsHyphen: line.dropsHyphen)
        }
        tables = reading.tables.map { table in
            Table(id: table.id, rows: table.rows, bounds: Self.numbers(table.bounds),
                  rowBounds: table.rowBounds.flatMap(Self.numbers), columnBounds: table.columnBounds.flatMap(Self.numbers))
        }
        links = reading.links.map { Link(url: $0.url.absoluteString, letters: Self.pack($0.letters)) }
    }

    /// The file's bytes: a compressed binary property list.
    static func encode(_ reading: TextReading) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try (encoder.encode(SavedReading(reading)) as NSData).compressed(using: .lzfse) as Data
    }

    static func decode(_ data: Data) -> Contents {
        guard let plain = decompress(data), let header = try? PropertyListDecoder().decode(Header.self, from: plain) else {
            return .unusable
        }
        if header.version > currentVersion { return .newer }
        guard header.version == currentVersion, let saved = try? PropertyListDecoder().decode(SavedReading.self, from: plain),
              let reading = saved.reading else { return .unusable }
        return .reading(reading)
    }

    /// The decompressed bytes, or nil if they are damaged or would pass the limit. Pages of the buffer that aren't written are
    /// never touched, so it costs only what the file really holds.
    private static func decompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: decompressedLimit)
        defer { buffer.deallocate() }
        let count = data.withUnsafeBytes { source -> Int in
            guard let start = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(buffer, decompressedLimit, start, source.count, nil, COMPRESSION_LZFSE)
        }
        // A full buffer means the output didn't fit.
        guard count > 0, count < decompressedLimit else { return nil }
        return Data(bytes: buffer, count: count)
    }

    /// The reading, or nil if any part is inconsistent.
    private var reading: TextReading? {
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        let length = text.count
        var restored: [TextReading.Line] = []
        for line in lines {
            guard let bounds = Self.rect(line.bounds), line.direction.count == 2 else { return nil }
            let boxes = Self.unpack(line.boxes)
            guard boxes.count == line.text.count else { return nil }
            if let start = line.start, start < 0 || start > length { return nil }
            restored.append(TextReading.Line(text: line.text, boxes: boxes, bounds: bounds,
                                             direction: CGVector(dx: line.direction[0], dy: line.direction[1]), wraps: line.wraps,
                                             paragraph: line.paragraph, selectable: line.selectable, start: line.start,
                                             dropsHyphen: line.dropsHyphen))
        }
        var restoredTables: [DocumentTable] = []
        for table in tables {
            guard let bounds = Self.rect(table.bounds) else { return nil }
            let rowBounds = Self.rects(table.rowBounds), columnBounds = Self.rects(table.columnBounds)
            guard !table.rows.isEmpty, rowBounds.count == table.rows.count, !columnBounds.isEmpty,
                  table.rows.allSatisfy({ $0.count == columnBounds.count }) else { return nil }
            restoredTables.append(DocumentTable(id: table.id, rows: table.rows, bounds: bounds, rowBounds: rowBounds, columnBounds: columnBounds))
        }
        var restoredLinks: [ImageLink] = []
        for link in links {
            guard let url = URL(string: link.url) else { return nil }
            if let restored = ImageLink(url: url, letters: Self.unpack(link.letters)) { restoredLinks.append(restored) }
        }
        return TextReading(size: CGSize(width: width, height: height), text: text, lines: restored, tables: restoredTables,
                           links: restoredLinks)
    }

    private static func numbers(_ rect: CGRect) -> [Double] { [rect.minX, rect.minY, rect.width, rect.height] }

    private static func rect(_ numbers: [Double]) -> CGRect? {
        guard numbers.count == 4, numbers.allSatisfy(\.isFinite) else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }

    private static func rects(_ numbers: [Double]) -> [CGRect] {
        guard numbers.count.isMultiple(of: 4) else { return [] }
        return stride(from: 0, to: numbers.count, by: 4).compactMap { rect(Array(numbers[$0..<($0 + 4)])) }
    }

    private static func pack(_ boxes: [CGRect]) -> Data {
        var values: [Float32] = []
        values.reserveCapacity(boxes.count * 4)
        for box in boxes {
            if box.isNull || !box.minX.isFinite || !box.minY.isFinite {
                values += [.nan, .nan, .nan, .nan]
            } else {
                values += [Float32(box.minX), Float32(box.minY), Float32(box.width), Float32(box.height)]
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func unpack(_ data: Data) -> [CGRect] {
        guard data.count.isMultiple(of: 16) else { return [] }
        var values = [Float32](repeating: 0, count: data.count / 4)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return stride(from: 0, to: values.count, by: 4).map { n in
            values[n].isNaN ? .null : CGRect(x: CGFloat(values[n]), y: CGFloat(values[n + 1]), width: CGFloat(values[n + 2]),
                                             height: CGFloat(values[n + 3]))
        }
    }
}
