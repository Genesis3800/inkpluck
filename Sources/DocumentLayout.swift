import CoreGraphics
import CoreText
import CryptoKit
import Foundation
import Vision

struct DocumentLine: Sendable {
    let text: String
    let bounds: CGRect
    let shouldWrapToNextLine: Bool?
}

struct DocumentLayout: Sendable {
    var formatting = ParagraphFormatting(paragraphs: [])
    var tables: [DocumentTable] = []
    /// The lines that can hold a web address. Only placing the links needs them.
    var lines: LinkReading = []
    /// QR codes that hold a web address.
    var codes: [ImageLink] = []

    @concurrent
    static func recognize(in pixels: CGImage, locatingTextLinks: Bool = false) async throws -> Self {
        let size = CGSize(width: pixels.width, height: pixels.height)
        var request = RecognizeDocumentsRequest()
        request.barcodeDetectionOptions.enabled = true
        request.barcodeDetectionOptions.symbologies = [.qr, .microQR]
        let documents = try await request.perform(on: pixels, orientation: .up)
        var layout = Self()
        var paragraphs: [[DocumentLine]] = []
        for observation in documents {
            try Task.checkCancellation()
            let document = observation.document
            for paragraph in document.paragraphs {
                let lines = paragraph.lines.map { line in
                    DocumentLine(text: line.transcript, bounds: line.boundingBox.toImageCoordinates(size, origin: .upperLeft),
                                 shouldWrapToNextLine: line.shouldWrapToNextLine)
                }
                if !lines.isEmpty { paragraphs.append(lines) }
            }
            for table in document.tables {
                try Task.checkCancellation()
                if let table = DocumentTable(table, imageSize: size) { layout.tables.append(table) }
            }
            if locatingTextLinks {
                for line in document.text.lines {
                    try Task.checkCancellation()
                    guard let text = line.topCandidates(1).first, text.string.contains(".") || text.string.contains("://"),
                          let boxes = letters(in: text, imageSize: size) else { continue }
                    layout.lines.append((text.string, boxes))
                }
            }
            for code in document.barcodes {
                try Task.checkCancellation()
                let bounds = code.boundingBox.toImageCoordinates(size, origin: .upperLeft).intersection(CGRect(origin: .zero, size: size))
                if let payload = code.payloadString, let url = await ImageLinks.webAddress(inCode: payload),
                   let link = ImageLink(url: url, letters: [bounds]) { layout.codes.append(link) }
            }
        }
        layout.formatting = ParagraphFormatting(paragraphs: paragraphs)
        return layout
    }

    /// A box for each character. This reader locates single characters in Chinese and Japanese. Elsewhere each one gets the
    /// box of its whole word, so they share its width. Sometimes the reader joins two words and then gives a line's boxes to
    /// the wrong ones. Letters in one word look several times as wide as in another, and the line is no use.
    private static func letters(in text: RecognizedText, imageSize: CGSize) -> [CGRect]? {
        func box(_ range: Range<String.Index>) -> CGRect {
            text.boundingBox(for: range)?.boundingBox.toImageCoordinates(imageSize, origin: .upperLeft) ?? .null
        }
        var words: [[CGRect]] = []
        var widths: [CGFloat] = []
        for word in text.string.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace) {
            let letters = word.indices.map { $0..<word.index(after: $0) }
            let whole = word.isEmpty ? .null : box(word.startIndex..<word.endIndex)
            guard let first = letters.first, box(first) == whole else {
                words.append(letters.map(box))
                continue
            }
            let width = whole.width / CGFloat(letters.count)
            words.append(letters.indices.map { CGRect(x: whole.minX + CGFloat($0) * width, y: whole.minY, width: width, height: whole.height) })
            if letters.count > 4, whole.width > whole.height { widths.append(width) }
        }
        if let narrowest = widths.min(), let widest = widths.max(), widest > narrowest * 3 { return nil }
        return Array(words.joined(separator: [.null]))
    }

    /// macOS compiles this model the first time an app uses it, which can take most of a minute and repeats
    /// after a system update. Do that before the user needs a table. A blank image prepares only half of it.
    @concurrent
    static func prepare() async {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 256, height: 96, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 96))
        let font = NSAttributedString.Key(kCTFontAttributeName as String)
        let words = NSAttributedString(string: "Hello table", attributes: [font: CTFontCreateWithName("Helvetica" as CFString, 32, nil)])
        context.textPosition = CGPoint(x: 20, y: 36)
        CTLineDraw(CTLineCreateWithAttributedString(words), context)
        if let image = context.makeImage() { _ = try? await recognize(in: image) }
    }
}

struct DocumentTable: Identifiable, Equatable, Sendable {
    let id: String
    let rows: [[String]]
    /// Image pixels measured from the top left, in the same space as the selection canvas.
    let bounds: CGRect
    let rowBounds: [CGRect]
    let columnBounds: [CGRect]

    init?(_ table: DocumentObservation.Container.Table, imageSize: CGSize) {
        let sourceRows = table.rows
        let rowCount = sourceRows.count
        let columnCount = table.columns.count
        let bounds = Self.rect(table.boundingRegion, in: imageSize)
        guard rowCount > 0, columnCount > 0, !bounds.isEmpty else { return nil }
        var rows = Array(repeating: Array(repeating: "", count: columnCount), count: rowCount)
        var xEdges = Array(repeating: [CGFloat](), count: columnCount + 1)
        var yEdges = Array(repeating: [CGFloat](), count: rowCount + 1)
        for (index, row) in sourceRows.enumerated() {
            for cell in row where cell.rowRange.lowerBound == index {
                let column = cell.columnRange.lowerBound
                guard rows[index].indices.contains(column), cell.columnRange.upperBound < columnCount,
                      cell.rowRange.upperBound < rowCount else { continue }
                // A merged cell contributes its outer edges and one value at its top-left corner.
                rows[index][column] = cell.content.text.transcript
                let box = Self.rect(cell.content.boundingRegion, in: imageSize).intersection(bounds)
                guard !box.isEmpty else { continue }
                xEdges[column].append(box.minX)
                xEdges[cell.columnRange.upperBound + 1].append(box.maxX)
                yEdges[index].append(box.minY)
                yEdges[cell.rowRange.upperBound + 1].append(box.maxY)
            }
        }

        self.rows = rows
        self.bounds = bounds
        let xs = Self.edges(xEdges, from: bounds.minX, to: bounds.maxX)
        let ys = Self.edges(yEdges, from: bounds.minY, to: bounds.maxY)
        rowBounds = (0..<rowCount).map {
            CGRect(x: bounds.minX, y: ys[$0], width: bounds.width, height: ys[$0 + 1] - ys[$0])
        }
        columnBounds = (0..<columnCount).map {
            CGRect(x: xs[$0], y: bounds.minY, width: xs[$0 + 1] - xs[$0], height: bounds.height)
        }
        // Bind stored edits to both source content and location, including repeated tables.
        let encoded = (try? JSONEncoder().encode(rows)) ?? Data()
        id = "\(Int(bounds.midX.rounded())):\(Int(bounds.midY.rounded())):" +
            Data(SHA256.hash(data: encoded)).base64EncodedString()
    }

    /// Preserve the measured dividers of unequal cells. Interpolate positions only where
    /// Vision supplied no usable edge, such as an entire column covered by merged cells.
    private static func edges(_ samples: [[CGFloat]], from start: CGFloat, to end: CGFloat) -> [CGFloat] {
        var edges = Array(repeating: start, count: samples.count)
        var previous = 0
        for index in 1..<samples.count {
            let edge: CGFloat
            if index == samples.count - 1 {
                edge = end
            } else {
                let positions = samples[index].sorted()
                guard !positions.isEmpty else { continue }
                edge = (positions[(positions.count - 1) / 2] + positions[positions.count / 2]) / 2
                guard edge > edges[previous], edge < end else { continue }
            }
            for missing in (previous + 1)..<index {
                let fraction = CGFloat(missing - previous) / CGFloat(index - previous)
                edges[missing] = edges[previous] + (edge - edges[previous]) * fraction
            }
            edges[index] = edge
            previous = index
        }
        return edges
    }

    /// During a drag, an endpoint outside the table snaps to its nearest outer cell.
    func cell(at point: CGPoint) -> (row: Int, column: Int) {
        let row = rowBounds.firstIndex { point.y < $0.maxY } ?? rowBounds.count - 1
        let column = columnBounds.firstIndex { point.x < $0.maxX } ?? columnBounds.count - 1
        return (row, column)
    }

    func bounds(rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> CGRect {
        guard contains(rows: rows, columns: columns) else { return .null }
        return rowBounds[rows.lowerBound].union(rowBounds[rows.upperBound])
            .intersection(columnBounds[columns.lowerBound].union(columnBounds[columns.upperBound]))
    }

    func contains(rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> Bool {
        rowBounds.indices.contains(rows.lowerBound) && rowBounds.indices.contains(rows.upperBound) &&
        columnBounds.indices.contains(columns.lowerBound) && columnBounds.indices.contains(columns.upperBound)
    }

    private static func rect(_ region: NormalizedRegion, in size: CGSize) -> CGRect {
        let rect = region.normalizedPath.boundingBoxOfPath
        guard rect.isFiniteRectangle else { return .null }
        return NormalizedRect(normalizedRect: rect).toImageCoordinates(size, origin: .upperLeft)
            .intersection(CGRect(origin: .zero, size: size))
    }
}

private extension CGRect {
    var isFiniteRectangle: Bool {
        !isEmpty && minX.isFinite && maxX.isFinite && minY.isFinite && maxY.isFinite
    }
}

struct TableSelection: Codable, Sendable {
    let tableID: String
    var rows: Set<Int> = []
    /// A missing column range in a build 20 draft means that whole rows were selected.
    var columns: ClosedRange<Int>?
    var isActive = true
    var includesHeaders = false
    private typealias CellEdits = [Int: [Int: String]]
    private var edits: CellEdits = [:]
    private var otherTableEdits: [String: CellEdits]?

    init(tableID: String) { self.tableID = tableID }

    func selectingTable(_ id: String) -> Self {
        guard id != tableID else { return self }
        var next = Self(tableID: id)
        var saved = otherTableEdits ?? [:]
        next.edits = saved.removeValue(forKey: id) ?? [:]
        if !edits.isEmpty { saved[tableID] = edits }
        next.otherTableEdits = saved.isEmpty ? nil : saved
        return next
    }

    func selectedColumns(in table: DocumentTable) -> ClosedRange<Int>? {
        guard table.id == tableID, !rows.isEmpty, rows.allSatisfy(table.rows.indices.contains) else { return nil }
        let range = columns ?? 0...(table.columnBounds.count - 1)
        guard table.columnBounds.indices.contains(range.lowerBound),
              table.columnBounds.indices.contains(range.upperBound) else { return nil }
        return range
    }

    func previewRows(in table: DocumentTable) -> [Int] {
        guard selectedColumns(in: table) != nil else { return [] }
        return table.rows.indices.filter { rows.contains($0) || (includesHeaders && $0 == 0) }
    }

    func text(in table: DocumentTable, row: Int, column: Int) -> String {
        guard table.rows.indices.contains(row), table.rows[row].indices.contains(column) else { return "" }
        return edits[row]?[column] ?? table.rows[row][column]
    }

    mutating func setText(_ text: String, in table: DocumentTable, row: Int, column: Int) {
        guard table.id == tableID, table.rows.indices.contains(row), table.rows[row].indices.contains(column) else { return }
        if text.utf8.elementsEqual(table.rows[row][column].utf8) {
            edits[row]?[column] = nil
            if edits[row]?.isEmpty == true { edits[row] = nil }
        } else {
            edits[row, default: [:]][column] = text
        }
    }

    func tsv(in table: DocumentTable) -> String {
        guard let columns = selectedColumns(in: table) else { return "" }
        return previewRows(in: table).map { row in
            columns.map { column in
                let value = text(in: table, row: row, column: column)
                if value.contains(where: { $0 == "\t" || $0.isNewline || $0 == "\"" }) {
                    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return value
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }
}
