import CoreGraphics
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

    @concurrent
    static func recognize(in pixels: CGImage) async throws -> Self {
        let size = CGSize(width: pixels.width, height: pixels.height)
        var request = RecognizeDocumentsRequest()
        request.barcodeDetectionOptions.enabled = false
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
        }
        layout.formatting = ParagraphFormatting(paragraphs: paragraphs)
        return layout
    }
}

struct DocumentTable: Identifiable, Equatable, Sendable {
    let id: String
    let rows: [[String]]
    /// Image pixels measured from the top left, in the same space as the selection canvas.
    let bounds: CGRect
    let rowBounds: [CGRect]

    init?(_ table: DocumentObservation.Container.Table, imageSize: CGSize) {
        let sourceRows = table.rows
        let rowCount = sourceRows.count
        let columnCount = table.columns.count
        let bounds = Self.rect(table.boundingRegion, in: imageSize)
        guard rowCount > 0, columnCount > 0, !bounds.isEmpty else { return nil }
        var rows = Array(repeating: Array(repeating: "", count: columnCount), count: rowCount)
        var extents = Array(repeating: CGRect.null, count: rowCount)
        for (index, row) in sourceRows.enumerated() {
            for cell in row where cell.rowRange.lowerBound == index {
                let column = cell.columnRange.lowerBound
                guard rows[index].indices.contains(column) else { continue }
                // Merged cells occupy one value at their top-left corner in a rectangular paste.
                rows[index][column] = cell.content.text.transcript
                if cell.rowRange.count == 1 {
                    let box = Self.rect(cell.content.boundingRegion, in: imageSize)
                    if !box.isEmpty { extents[index] = extents[index].union(box) }
                }
            }
        }

        // The whitespace between two lines is a usable row target too.
        let centers = extents.enumerated().map { index, box in
            box.isNull ? bounds.minY + bounds.height * (CGFloat(index) + 0.5) / CGFloat(rowCount) : box.midY
        }
        var edges = [bounds.minY]
        for index in 1..<rowCount {
            edges.append(min(bounds.maxY, max(edges[index - 1], (centers[index - 1] + centers[index]) / 2)))
        }
        edges.append(bounds.maxY)
        self.rows = rows
        self.bounds = bounds
        rowBounds = (0..<rowCount).map {
            CGRect(x: bounds.minX, y: edges[$0], width: bounds.width, height: edges[$0 + 1] - edges[$0])
        }
        // Bind stored edits to both source content and location, including repeated tables.
        let encoded = (try? JSONEncoder().encode(rows)) ?? Data()
        id = "\(Int(bounds.midX.rounded())):\(Int(bounds.midY.rounded())):" +
            Data(SHA256.hash(data: encoded)).base64EncodedString()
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
    var isActive = true
    var includesHeaders = true
    private var edits: [Int: [Int: String]] = [:]

    init(tableID: String) { self.tableID = tableID }

    func previewRows(in table: DocumentTable) -> [Int] {
        guard table.id == tableID, !rows.isEmpty else { return [] }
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
        previewRows(in: table).map { row in
            table.rows[row].indices.map { column in
                let value = text(in: table, row: row, column: column)
                if value.contains(where: { $0 == "\t" || $0.isNewline || $0 == "\"" }) {
                    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return value
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }
}
