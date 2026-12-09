import AppKit
import UniformTypeIdentifiers

@MainActor
enum TableChecks {
    static let sourceRows = [
        ["Plan", "Seats", "Monthly"],
        ["Solo", "1", "$9"],
        ["Team", "5", "$29"],
        ["Studio", "12", "$59"]
    ]

    static func fixturePNG() throws -> Data {
        let width = 1120
        let height = 560
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Table image context") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSBezierPath(rect: CGRect(x: 0, y: 0, width: width, height: height)).fill()

        let columns: [CGFloat] = [64, 405, 712, 1056]
        let top: CGFloat = 510
        let rowHeight: CGFloat = 110
        for (rowIndex, values) in sourceRows.enumerated() {
            let bottom = top - CGFloat(rowIndex + 1) * rowHeight
            for (column, value) in values.enumerated() {
                let rect = CGRect(x: columns[column], y: bottom, width: columns[column + 1] - columns[column], height: rowHeight)
                if rowIndex == 0 {
                    NSColor(white: 0.94, alpha: 1).setFill()
                    NSBezierPath(rect: rect).fill()
                }
                NSColor(white: 0.25, alpha: 1).setStroke()
                NSBezierPath(rect: rect).stroke()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 36, weight: rowIndex == 0 ? .semibold : .regular), .foregroundColor: NSColor.black
                ]
                (value as NSString).draw(at: CGPoint(x: rect.minX + 24, y: rect.midY - 21), withAttributes: attributes)
            }
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Encoding table image") }
        return data
    }

    static func run() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = HistoryStore(directory: temp)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await waitUntil("fresh private table history") { model.historySettingsReady }
        model.paste([NSItemProvider(item: try fixturePNG() as NSData, typeIdentifier: UTType.png.identifier)])
        try await waitUntil("document analysis of table fixture", timeout: .seconds(120)) { model.result?.document != nil }
        guard let table = model.tables.first, let id = model.activeHistoryID else {
            throw CheckFailure("Vision did not detect the source table in the screenshot")
        }
        try check(table.rows == sourceRows && table.rowBounds.count == 4, "Vision returns the original four rows and their cells")
        try check(zip(table.rowBounds, table.rowBounds.dropFirst()).allSatisfy { $0.maxY <= $1.minY + 0.01 },
                  "Row geometry runs top to bottom")
        try check(!model.isSelectingRows, "Detecting a table keeps normal text selection active")
        model.toggleRowSelection()
        model.setTableRow(1, in: table.id, selected: true)
        model.setTableRow(3, in: table.id, selected: true)
        model.setTableRow(1, in: table.id, selected: false)
        try check(model.previewRowIndices == [0,3], "The row menu adds and removes nonadjacent rows")
        model.commitRows(tableID: table.id, rows: 3...3, additive: false)
        model.commitRows(tableID: table.id, rows: 1...1, additive: true)
        model.commitRows(tableID: table.id, rows: 1...1, additive: true)
        try check(model.previewRowIndices == [0,1,3], "Disjoint selections stay in original row order with one header")
        model.editTableCell(row: 3, column: 2, text: "$49")
        model.copy(all: false)
        let expected = "Plan\tSeats\tMonthly\nSolo\t1\t$9\nStudio\t12\t$49"
        try check(board.string(forType: .tabularText) == expected && board.string(forType: .string) == expected,
                  "Copy Table includes corrected cells as tabular and plain text")
        model.setIncludesTableHeaders(false)
        model.editTableCell(row: 1, column: 0, text: "A\t\"quoted\"\nplan")
        model.copyTable()
        let escaped = "\"A\t\"\"quoted\"\"\nplan\"\t1\t$9\nStudio\t12\t$49"
        try check(board.string(forType: .tabularText) == escaped, "Tabs, quotes and newlines in edited cells keep their boundaries")
        model.toggleRowSelection()
        model.toggleRowSelection()
        try check(model.tableCellText(row: 3, column: 2) == "$49", "Leaving row mode preserves its corrections")
        try model.prepareForUpdateRelaunch()
        await model.finishHistory()

        let reopened = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: temp))
        reopened.opened()
        try await waitUntil("restored table editing mode", timeout: .seconds(120)) { reopened.isSelectingRows }
        try check(reopened.activeHistoryID == id && !reopened.includesTableHeaders && reopened.previewRowIndices == [1,3],
                  "History restoration recovers the current table, selected rows and header choice")
        reopened.copyTable()
        try check(board.string(forType: .tabularText) == escaped, "History restoration retains exact table edits")
        await reopened.finishHistory()

        guard let document = model.result?.document else { throw CheckFailure("Missing recognized table") }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let delayed = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: temp)) { _ in
            for await _ in gate { break }
            return document
        }
        delayed.opened()
        try await waitUntil("character selection before table restoration") { delayed.result?.fragmentMap != nil }
        guard let span = delayed.result?.fragmentMap?.span(in: 0..<1) else { throw CheckFailure("Missing text range") }
        delayed.commitFragment(span, additive: false)
        delayed.editCopyPreview("My correction")
        release.yield(())
        try await waitUntil("delayed table result") { !delayed.tables.isEmpty }
        try check(!delayed.isSelectingRows && delayed.selectionText == "My correction",
                  "A late table result preserves a new text selection and its edited preview")
        delayed.toggleRowSelection()
        try check(delayed.previewRowIndices == [1,3] && delayed.tableCellText(row: 3, column: 2) == "$49",
                  "Returning to table mode still restores the previously saved rows and cells")
        await delayed.finishHistory()
    }
}
