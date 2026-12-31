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
    let formatting: ParagraphFormatting
    let tables: [DocumentTable]
    /// The cells of each table, by its identity, that show something in the picture but came back empty from the reader, so
    /// that it can be typed. Worked out each time a reading is shown, and never saved.
    var unreadCells: [String: Set<TableCell>] = [:]

    init(_ reading: TextReading) {
        formatting = ParagraphFormatting(paragraphs: reading.paragraphs)
        tables = reading.tables
    }

    /// The reader can return nothing for a digit that stands alone, a 0 above all, and for ticks and other small signs. Finds
    /// the empty cells of a reading's tables that show something as tall as a letter besides the letters that were read and
    /// the table's own lines.
    @concurrent
    static func unreadCells(of reading: TextReading, in pixels: CGImage) async -> [String: Set<TableCell>] {
        // Only the letters' own places count as read, as a line can run across several cells.
        let letters = reading.lines.flatMap { line in
            let placed = line.boxes.filter { !$0.isNull && !$0.isEmpty }
            return placed.isEmpty && !line.bounds.isNull ? [line.bounds] : placed
        }
        var found: [String: Set<TableCell>] = [:]
        for table in reading.tables where !Task.isCancelled {
            let empty = table.rows.indices.flatMap { row in
                table.rows[row].indices.filter { table.rows[row][$0].allSatisfy(\.isWhitespace) }.map { TableCell(row: row, column: $0) }
            }
            let area = table.bounds.integral.intersection(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
            // Black text on a see-through background is read from a copy drawn onto white, so look at that copy.
            guard !empty.isEmpty, !area.isNull, let crop = pixels.cropping(to: area), let ink = InkMap(crop.drawnOnWhite() ?? crop)
            else { continue }
            let near = letters.filter { $0.intersects(area) }.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) }
            let heights = near.map(\.height).sorted()
            let rowHeights = table.rowBounds.map(\.height).sorted()
            let letterHeight = heights.isEmpty ? rowHeights[rowHeights.count / 2] * 0.5 : heights[heights.count / 2]
            let unread = empty.filter { cell in
                let box = table.bounds(rows: cell.row...cell.row, columns: cell.column...cell.column).offsetBy(dx: -area.minX, dy: -area.minY)
                return ink.showsUnread(in: box, besides: near.filter { $0.intersects(box) }, letterHeight: letterHeight)
            }
            if !unread.isEmpty { found[table.id] = Set(unread) }
        }
        return found
    }

    /// Tables read exactly as build 28 read them. Saved cells refer to a table by an identity made from its text and place,
    /// and the tuned reader may find a table slightly differently. This finds the table those cells were made for.
    @concurrent
    static func tablesAsInBuild28(in pixels: CGImage) async throws -> [DocumentTable] {
        // Switching images cancels a recovery that is still waiting for its turn. It then doesn't read the image at all.
        try Task.checkCancellation()
        let size = CGSize(width: pixels.width, height: pixels.height)
        var request = RecognizeDocumentsRequest()
        request.barcodeDetectionOptions.enabled = true
        request.barcodeDetectionOptions.symbologies = [.qr, .microQR]
        let documents = try await request.perform(on: pixels, orientation: .up)
        return documents.flatMap { observation in
            observation.document.tables.compactMap { DocumentTable($0, imageSize: size) }
        }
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
        id = Self.identity(rows: rows, bounds: bounds)
    }

    /// A table rebuilt from saved or joined parts. Its identity comes from its text and place, as for a table just read.
    init?(rows: [[String]], bounds: CGRect, rowBounds: [CGRect], columnBounds: [CGRect]) {
        guard !rows.isEmpty, rows.count == rowBounds.count, !columnBounds.isEmpty,
              rows.allSatisfy({ $0.count == columnBounds.count }), !bounds.isNull, !bounds.isEmpty else { return nil }
        self.init(id: Self.identity(rows: rows, bounds: bounds), rows: rows, bounds: bounds, rowBounds: rowBounds, columnBounds: columnBounds)
    }

    /// A table exactly as saved, keeping the identity its saved cells refer to.
    init(id: String, rows: [[String]], bounds: CGRect, rowBounds: [CGRect], columnBounds: [CGRect]) {
        self.id = id
        self.rows = rows
        self.bounds = bounds
        self.rowBounds = rowBounds
        self.columnBounds = columnBounds
    }

    /// Bind stored edits to both source content and location, including repeated tables.
    static func identity(rows: [[String]], bounds: CGRect) -> String {
        let encoded = (try? JSONEncoder().encode(rows)) ?? Data()
        return "\(Int(bounds.midX.rounded())):\(Int(bounds.midY.rounded())):" + Data(SHA256.hash(data: encoded)).base64EncodedString()
    }

    /// The same table in a picture that was moved or resized. Its identity follows its new place.
    func transformed(by transform: CGAffineTransform) -> DocumentTable {
        let moved = bounds.applying(transform)
        return DocumentTable(rows: rows, bounds: moved, rowBounds: rowBounds.map { $0.applying(transform) },
                             columnBounds: columnBounds.map { $0.applying(transform) }) ?? self
    }

    func offsetBy(y: CGFloat) -> DocumentTable { transformed(by: CGAffineTransform(translationX: 0, y: y)) }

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

/// One cell of a table: its row and its column.
struct TableCell: Hashable, Sendable {
    let row: Int
    let column: Int
}

struct TableSelection: Codable, Sendable {
    let tableID: String
    var rows: Set<Int> = []
    /// A missing column range in a build 20 draft means that whole rows were selected.
    var columns: ClosedRange<Int>?
    var isActive = true
    var includesHeaders = false
    /// Which drag added each selected row, counted per image. Rows saved before it existed have none and count as older.
    var rowDrags: [Int: Int]?
    private typealias CellEdits = [Int: [Int: String]]
    private var edits: CellEdits = [:]
    private var otherTableEdits: [String: CellEdits]?

    init(tableID: String) { self.tableID = tableID }

    /// Every table this selection and its kept edits refer to.
    var referencedTableIDs: Set<String> {
        var ids: Set<String> = [tableID]
        if let otherTableEdits { ids.formUnion(otherTableEdits.keys) }
        return ids
    }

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
