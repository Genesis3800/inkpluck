import AppKit
import SwiftUI

@MainActor
enum DocumentInteractionChecks {
    static func run() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        let image = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/room-rates.png"))
        try await collectAndOpen(image, in: model, on: board)
        try await waitUntil("table detection and source geometry", timeout: .seconds(120)) {
            model.result?.fragmentMap != nil && !model.tables.isEmpty
        }
        guard let result = model.result, let table = model.tables.first, table.rowBounds.count == 5, table.columnBounds.count == 5 else {
            throw CheckFailure("Expected five rows and five columns in the Room rates fixture.")
        }
        host.layoutSubtreeIfNeeded()
        guard let surface: NSImageView = descendant(of: host, matching: { $0.image === result.image }) else {
            throw CheckFailure("Missing table screenshot.")
        }
        try check(!model.isSelectingCells, "Detecting a table leaves ordinary text selection active")
        try await pressButton("selectTableCells", in: host)
        try await waitUntil("cell mode") { model.isSelectingCells }
        func hasCellChooser(_ element: AnyObject) -> Bool {
            if element.accessibilityIdentifier?() == "chooseTableCells" || element.accessibilityLabel?() == "Choose Cells" { return true }
            return (element.accessibilityChildren?() ?? []).contains { hasCellChooser($0 as AnyObject) }
        }
        try await waitUntil("keyboard and VoiceOver cell chooser") {
            host.layoutSubtreeIfNeeded()
            return hasCellChooser(host)
        }

        func center(_ row: Int, _ col: Int) -> CGPoint {
            let box = table.bounds(rows: row...row, columns: col...col)
            return CGPoint(x: box.midX, y: box.midY)
        }
        func select(_ r: Int, _ c: Int, through endRow: Int, _ endCol: Int, adding: Bool = false) async throws {
            try await drag(in: surface, image: result.image, from: center(r, c), to: center(endRow, endCol),
                           modifiers: adding ? .command : [])
        }
        try await select(3, 3, through: 2, 2)
        try await waitUntil("backwards interior range") { model.previewRowIndices == [2, 3] && model.previewColumnIndices == [2, 3] }
        let middle = "$210\t$250\n$260\t$310"
        try copyShortcut(in: panel, clipboard: board, expected: middle, label: "Four interior cells")
        let corner = table.bounds(rows: 2...3, columns: 2...3)
        try await drag(in: surface, image: result.image, from: CGPoint(x: corner.maxX, y: corner.maxY),
                       to: center(4, 4))
        try await waitUntil("two-dimensional corner resize") {
            model.previewRowIndices == [2, 3, 4] && model.previewColumnIndices == [2, 3, 4]
        }
        try await select(1, 2, through: 1, 3)
        try await select(3, 3, through: 3, 2, adding: true)
        try await select(3, 2, through: 3, 3, adding: true)
        let original = "$160\t$190\n$260\t$310"
        try copyShortcut(in: panel, clipboard: board, expected: original, label: "Nonadjacent bands with the same columns")
        try await select(2, 1, through: 2, 2, adding: true)
        try check(model.previewRowIndices == [1, 3] && model.previewColumnIndices == [2, 3] && model.notice != nil,
                  "Shifted columns of equal width keep the existing selection")
        try copyShortcut(in: panel, clipboard: board, expected: original, label: "Selection after incompatible ⌘-drag")
        model.setIncludesTableHeaders(true)
        try copyShortcut(in: panel, clipboard: board, expected: "Full day\tWeekend\n" + original, label: "Only the selected headings")
        model.setIncludesTableHeaders(false)

        let fullHost = NSHostingView(rootView: FullImageView(model: model).environment(\.accessibilityEnabled, true))
        let full = InkpluckWindow(contentRect: CGRect(x: -16000, y: -16000, width: 900, height: 640),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        full.contentView = fullHost
        full.orderBack(nil)
        defer { full.orderOut(nil) }
        func priceField() -> NSTextField? {
            fullHost.layoutSubtreeIfNeeded()
            return descendant(of: fullHost) { (field: NSTextField) in field.isEditable && field.stringValue == "$160" }
        }
        try await waitUntil("editable price cell in Full View") { priceField() != nil }
        guard let field = priceField(), full.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
            throw CheckFailure("Could not edit the price cell.")
        }
        editor.insertText("$165", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await pressButton("copyTable", in: fullHost)
        let corrected = original.replacingOccurrences(of: "$160", with: "$165")
        try check(board.string(forType: .string) == corrected,
                  "Copy Table includes the active cell edit and keeps the cell in its source column")
        try await pressButton("copyTable", in: host)
        try check(board.string(forType: .string) == corrected, "Compact and Full View share the edited cells")
        try await pressButton("selectTableCells", in: host)
        try check(!model.isSelectingCells, "Leaving cell mode restores ordinary screenshot selection")
        try await checkParagraph(in: host, fullHost: fullHost, model: model, clipboard: board)
    }

    private static func checkParagraph(in host: NSView, fullHost: NSView, model: PanelModel, clipboard: NSPasteboard) async throws {
        let url = URL(fileURLWithPath: "Tests/Fixtures/wrapped-paragraphs.png")
        let bytes = try Data(contentsOf: url)
        let previous = model.result?.image
        try await collectAndOpen(bytes, in: model, on: clipboard)
        try await waitUntil("paragraph image and character geometry") {
            model.result?.image !== previous && model.result?.fragmentMap != nil
        }
        host.layoutSubtreeIfNeeded()
        guard let result = model.result, let firstLine = result.fragmentMap?.firstTextBounds,
              let surface: NSImageView = descendant(of: host, matching: { $0.image === result.image }) else {
            throw CheckFailure("Missing paragraph selection surface.")
        }
        // Four printed lines at x=48, separated into two paragraphs in the fixture.
        let lastWidth = ("trip takes about an hour." as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 32)]).width
        try await drag(in: surface, image: result.image, from: CGPoint(x: firstLine.minX, y: firstLine.midY),
                       to: CGPoint(x: 48 + lastWidth, y: firstLine.midY + 199))
        try await waitUntil("multiline source selection") { model.selectionText.contains("trip takes about an hour") }
        let exact = model.selectionText
        let changeCount = clipboard.changeCount
        try await waitUntil("Vision paragraph boundaries", timeout: .seconds(120)) { model.canJoinWrappedLines }
        let panelSize = host.fittingSize
        func hasNotice(_ text: String, in element: AnyObject, within bounds: CGRect) -> Bool {
            if element.accessibilityIdentifier?() == "copyFooterNotice", element.accessibilityRole?() == .staticText,
               let frame = element.accessibilityFrame?(), !frame.isEmpty, bounds.contains(frame) {
                // SwiftUI exposes a static text value through its AX node, independent of its concrete class.
                let value: String? = element.accessibilityValue?()
                return value == text || element.accessibilityLabel?() == text
            }
            return (element.accessibilityChildren?() ?? []).contains { hasNotice(text, in: $0 as AnyObject, within: bounds) }
        }
        func checkFooters(_ message: String, alongside button: String) async throws {
            try await waitUntil("visible and accessible \(message) alongside \(button) in both views") {
                [host, fullHost].allSatisfy { view in
                    view.layoutSubtreeIfNeeded()
                    guard let bounds = view.window?.convertToScreen(view.convert(view.bounds, to: nil)) else { return false }
                    return hasNotice(message, in: view, within: bounds) && accessibilityButton(button, in: view) != nil
                }
            }
            try check(host.fittingSize == panelSize, "The compact panel keeps its size while showing " + message)
        }
        model.reportUnlocatedText()
        try await checkFooters("Part of that text couldn’t be located. Use Show Transcript.", alongside: "joinWrappedLines")
        try await pressButton("joinWrappedLines", in: host)
        let paragraphs = model.selectionText.split(separator: "\n", omittingEmptySubsequences: true)
        try check(paragraphs.count == 2 && paragraphs[0].contains("path stays dry") &&
                  paragraphs[1].contains("return trip takes") && clipboard.changeCount == changeCount,
                  "Join Wrapped Lines reflows both recognized paragraphs in the editable preview")
        model.copy(all: false)
        try await checkFooters("Copied selection.", alongside: "undoJoinWrappedLines")
        try check(clipboard.string(forType: .string) == model.selectionText,
                  "Copy Selection writes precisely the joined preview")
        try await pressButton("undoJoinWrappedLines", in: host)
        try check(model.selectionText == exact, "Undo restores the exact original selected text and line breaks")
    }
}
