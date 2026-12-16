import AppKit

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
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = HistoryStore(directory: temp)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await waitUntil("fresh private table history") { model.historySettingsReady }
        try await collectAndOpen(fixturePNG(), in: model, on: board)
        try await waitUntil("document analysis of table fixture", timeout: .seconds(120)) { model.result?.document != nil }
        guard let table = model.tables.first, let id = model.activeHistoryID else {
            throw CheckFailure("Vision did not detect the source table in the screenshot")
        }
        try check(table.rows == sourceRows && table.rowBounds.count == 4, "Vision returns the original four rows and their cells")
        try check(zip(table.rowBounds, table.rowBounds.dropFirst()).allSatisfy { $0.maxY <= $1.minY + 0.01 },
                  "Row geometry runs top to bottom")
        try check(!model.isSelectingCells, "Detecting a table keeps normal text selection active")
        model.toggleCellSelection()
        try check(!model.includesTableHeaders && !model.canCopyTable, "A new table starts without headers or a copy target")
        let block = table.bounds(rows: 1...2, columns: 1...2)
        let upperLeft = table.cell(at: CGPoint(x: block.minX + 1, y: block.minY + 1))
        let lowerRight = table.cell(at: CGPoint(x: block.maxX - 1, y: block.maxY - 1))
        try check(upperLeft == (1, 1) && lowerRight == (2, 2) && abs(block.minX - 405) < 16,
                  "The selection fits the visible dividers of the source cells")
        model.commitCells(tableID: table.id, rows: 1...2, columns: 1...2, additive: false)
        model.copy(all: false)
        try check(board.string(forType: .string) == "1\t$9\n5\t$29", "A two-by-two selection copies exactly four cells")
        model.setIncludesTableHeaders(true)
        model.copyTable()
        try check(board.string(forType: .tabularText) == "Seats\tMonthly\n1\t$9\n5\t$29",
                  "Include headers prepends only the selected column headings")
        model.commitCells(tableID: table.id, rows: 0...0, columns: 1...2, additive: true)
        model.setIncludesTableHeaders(false)
        try check(model.previewRowIndices == [0,1,2], "Disabling headers retains an explicitly selected first row")
        model.removeCells(tableID: table.id, rows: 0...1, columns: 1...2)
        try check(model.previewRowIndices == [2], "The accessible range chooser removes only the requested rows")

        model.commitCells(tableID: table.id, rows: 3...3, columns: 1...2, additive: false)
        model.editTableCell(row: 3, column: 2, text: "$49")
        model.commitCells(tableID: table.id, rows: 1...1, columns: 0...1, additive: true)
        model.copyTable()
        try check(board.string(forType: .tabularText) == "12\t$49" && model.selectedColumnRange == 1...2,
                  "A shifted block of equal width cannot overwrite selected cells or edits")
        model.commitCells(tableID: table.id, rows: 1...1, columns: 1...2, additive: true)
        model.commitCells(tableID: table.id, rows: 1...1, columns: 1...2, additive: true)
        try check(model.previewRowIndices == [1,3], "Aligned blocks copy in screenshot order without repeated rows")
        model.resizeCells(tableID: table.id, replacingRows: 3...3, rows: 2...3, columns: 0...2)
        try check(model.previewRowIndices == [1,2,3] && model.selectedColumnRange == 0...2,
                  "Resizing a band keeps disjoint rows and shares the new column bounds")
        model.resizeCells(tableID: table.id, replacingRows: 3...3, rows: 3...3, columns: 1...1)
        try check(model.selectedColumnRange == 0...2, "A stale resize cannot modify a now-merged band")
        model.removeCells(tableID: table.id, rows: 2...2, columns: 0...2)
        model.setIncludesTableHeaders(true)
        model.copy(all: false)
        let expected = "Plan\tSeats\tMonthly\nSolo\t1\t$9\nStudio\t12\t$49"
        try check(board.string(forType: .tabularText) == expected && board.string(forType: .string) == expected,
                  "Copy Table includes corrected cells as tabular and plain text")
        model.setIncludesTableHeaders(false)
        model.commitCells(tableID: table.id, rows: 1...1, columns: 1...2, additive: false)
        model.commitCells(tableID: table.id, rows: 3...3, columns: 1...2, additive: true)
        model.editTableCell(row: 1, column: 1, text: "A\t\"quoted\"\nseat")
        model.copyTable()
        let escaped = "\"A\t\"\"quoted\"\"\nseat\"\t$9\n12\t$49"
        try check(board.string(forType: .tabularText) == escaped, "Tabs, quotes and newlines in edited cells keep their boundaries")
        model.commitCells(tableID: table.id, rows: 3...3, columns: 1...1, additive: false)
        model.editTableCell(row: 3, column: 1, text: "27\" Monitor")
        model.copyTable()
        try check(board.string(forType: .string) == "27\" Monitor" && board.string(forType: .tabularText) == "\"27\"\" Monitor\"",
                  "One copied cell pastes its own text as plain text and stays quoted as tabular text")
        model.editTableCell(row: 3, column: 1, text: "12")
        model.commitCells(tableID: table.id, rows: 1...1, columns: 1...1, additive: false)
        model.copyTable()
        let quotedCell = "\"A\t\"\"quoted\"\"\nseat\""
        try check(board.string(forType: .string) == quotedCell && board.string(forType: .tabularText) == quotedCell,
                  "One copied cell with a tab or line break stays quoted as plain text too")
        model.commitCells(tableID: table.id, rows: 1...1, columns: 1...2, additive: false)
        model.commitCells(tableID: table.id, rows: 3...3, columns: 1...2, additive: true)
        model.copyTable()
        try check(board.string(forType: .tabularText) == escaped, "The earlier cells and their edits are selected again")
        model.toggleCellSelection()
        model.toggleCellSelection()
        try check(model.tableCellText(row: 3, column: 2) == "$49", "Leaving cell selection preserves its corrections")
        try checkLegacyDraft(in: table)
        try model.prepareForUpdateRelaunch()
        await model.finishHistory()

        let reopened = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: temp))
        try await openImage(id, in: reopened)
        try await waitUntil("restored table editing mode", timeout: .seconds(120)) { reopened.isSelectingCells }
        try check(reopened.activeHistoryID == id && !reopened.includesTableHeaders && reopened.previewRowIndices == [1,3] &&
                  reopened.selectedColumnRange == 1...2,
                  "History restoration recovers selected bands, columns and header choice")
        reopened.copyTable()
        try check(board.string(forType: .tabularText) == escaped, "History restoration retains exact table edits")
        await reopened.finishHistory()

        guard let result = model.result, case .reading(var reading)? = try store.savedReading(for: id) else {
            throw CheckFailure("Missing saved table reading")
        }
        // Read the same values at another position to exercise distinct table identities.
        let crop = CGRect(x: 32, y: 0, width: result.pixels.width - 32, height: result.pixels.height)
        guard let cropped = result.pixels.cropping(to: crop),
              let otherTable = try await DocumentReader.read(cropped).tables.first,
              otherTable.id != table.id else { throw CheckFailure("Missing second table identity") }
        reading.tables.append(otherTable)
        guard try store.saveReading(reading, for: id) != nil else { throw CheckFailure("Could not save two tables") }
        let delayed = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: temp))
        try await openImage(id, in: delayed)
        try await waitUntil("saved reading with two tables", timeout: .seconds(120)) { delayed.isSelectingCells && delayed.tables.count == 2 }
        try check(delayed.previewRowIndices == [1,3] && delayed.tableCellText(row: 3, column: 2) == "$49",
                  "Reopening restores the previously saved rows and cells from the saved reading")
        delayed.commitCells(tableID: otherTable.id, rows: 2...2, columns: 1...2, additive: true)
        try check(delayed.selectedTable?.id == table.id && delayed.previewRowIndices == [1,3] && delayed.notice != nil,
                  "Command-drag across tables preserves the existing selection and explains the mismatch")
        delayed.setIncludesTableHeaders(true)
        delayed.commitCells(tableID: otherTable.id, rows: 3...3, columns: 2...2, additive: false)
        try check(delayed.selectedTable?.id == otherTable.id && delayed.previewRowIndices == [3] &&
                  !delayed.includesTableHeaders && delayed.tableCellText(row: 3, column: 2) == "$59",
                  "A plain drag starts a fresh rectangle on another table without carrying headers or edits across")
        delayed.editTableCell(row: 3, column: 2, text: "$45")
        delayed.commitCells(tableID: table.id, rows: 3...3, columns: 2...2, additive: false)
        try check(delayed.previewRowIndices == [3] && !delayed.includesTableHeaders &&
                  delayed.tableCellText(row: 3, column: 2) == "$49",
                  "Returning to the first table starts a fresh selection and restores its corrected cell")
        await delayed.finishHistory()

        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: temp))
        try await openImage(id, in: restored)
        try await waitUntil("multi-table draft after relaunch", timeout: .seconds(120)) { restored.isSelectingCells }
        restored.copyTable()
        try check(restored.selectedTable?.id == table.id && board.string(forType: .tabularText) == "$49",
                  "The reopened history draft copies the first table's correction")
        restored.commitCells(tableID: otherTable.id, rows: 3...3, columns: 2...2, additive: false)
        restored.copyTable()
        try check(restored.tableCellText(row: 3, column: 2) == "$45" && board.string(forType: .tabularText) == "$45",
                  "After relaunch the same cell in the second table retains its own correction")
        await restored.finishHistory()
    }

    private static func checkLegacyDraft(in table: DocumentTable) throws {
        // Build 20 saved only rows, source-coordinate edits and the explicit header preference.
        let oldDraft: [String: Any] = ["tableID": table.id, "rows": [1,3], "isActive": true,
                                       "includesHeaders": true, "edits": ["3": ["2": "$49"]]]
        let raw = try JSONSerialization.data(withJSONObject: oldDraft)
        let selection = try JSONDecoder().decode(TableSelection.self, from: raw)
        try check(selection.selectedColumns(in: table) == 0...2 &&
                  selection.tsv(in: table) == "Plan\tSeats\tMonthly\nSolo\t1\t$9\nStudio\t12\t$49",
                  "Build 20 drafts retain whole rows, original headers and corrected cells")
        var damaged = selection
        damaged.columns = 7...9
        try check(damaged.previewRows(in: table).isEmpty && damaged.tsv(in: table).isEmpty,
                  "An invalid saved column range cannot silently copy extra cells")
    }
}
