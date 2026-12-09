import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum DocumentInteractionChecks {
    static func run() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board)
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        let image = try TableChecks.fixturePNG()
        model.paste([NSItemProvider(item: image as NSData, typeIdentifier: UTType.png.identifier)])
        try await waitUntil("table detection and source geometry", timeout: .seconds(120)) {
            model.result?.fragmentMap != nil && !model.tables.isEmpty
        }
        guard let result = model.result, let table = model.tables.first, table.rowBounds.count == 4 else {
            throw CheckFailure("Expected the four rows of the Studio plans fixture.")
        }
        host.layoutSubtreeIfNeeded()
        guard let surface: NSImageView = descendant(of: host, matching: { $0.image === result.image }) else {
            throw CheckFailure("Missing table screenshot.")
        }
        try check(!model.isSelectingRows, "Detecting a table leaves ordinary text selection active")
        try await pressButton("selectTableRows", in: host)
        try await waitUntil("row mode") { model.isSelectingRows }
        func hasRowMenu(_ element: AnyObject) -> Bool {
            if element.accessibilityIdentifier?() == "chooseTableRows" || element.accessibilityLabel?() == "Choose Rows" { return true }
            return (element.accessibilityChildren?() ?? []).contains { hasRowMenu($0 as AnyObject) }
        }
        try await waitUntil("keyboard and VoiceOver row menu") {
            host.layoutSubtreeIfNeeded()
            return hasRowMenu(host)
        }

        func dragRow(_ index: Int, adding: Bool) async throws {
            let row = table.rowBounds[index]
            let start = CGPoint(x: row.midX, y: row.midY)
            let end = CGPoint(x: row.midX + 10, y: row.midY)
            try await drag(in: surface, image: result.image, from: start, to: end,
                           modifiers: adding ? .command : [])
        }
        try await dragRow(3, adding: false)
        try await dragRow(1, adding: true)
        try await waitUntil("nonadjacent screenshot rows") { model.tableSelection?.rows == [1, 3] }
        let original = "Plan\tSeats\tMonthly\nSolo\t1\t$9\nStudio\t12\t$59"
        try copyShortcut(in: panel, clipboard: board, expected: original, label: "Table canvas")

        let fullHost = NSHostingView(rootView: FullImageView(model: model).environment(\.accessibilityEnabled, true))
        let full = InkpluckWindow(contentRect: CGRect(x: -16000, y: -16000, width: 900, height: 640),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        full.contentView = fullHost
        full.orderBack(nil)
        defer { full.orderOut(nil) }
        func priceField() -> NSTextField? {
            fullHost.layoutSubtreeIfNeeded()
            return descendant(of: fullHost) { (field: NSTextField) in field.isEditable && field.stringValue == "$9" }
        }
        try await waitUntil("editable price cell in Full View") { priceField() != nil }
        guard let field = priceField(), full.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
            throw CheckFailure("Could not edit the price cell.")
        }
        editor.insertText("$11", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await pressButton("copyTable", in: fullHost)
        let corrected = original.replacingOccurrences(of: "$9", with: "$11")
        try check(board.string(forType: .string) == corrected,
                  "Copy Table includes the active cell edit and pastes two rows under the correct headers")
        try await pressButton("copyTable", in: host)
        try check(board.string(forType: .string) == corrected, "Compact and Full View share the edited cells")
        try await pressButton("selectTableRows", in: host)
        try check(!model.isSelectingRows, "Leaving row mode restores ordinary screenshot selection")
        try await checkParagraph(in: host, model: model, clipboard: board)
    }

    private static func checkParagraph(in host: NSView, model: PanelModel, clipboard: NSPasteboard) async throws {
        let url = URL(fileURLWithPath: "Tests/Fixtures/wrapped-paragraphs.png")
        let bytes = try Data(contentsOf: url)
        let previous = model.result?.image
        model.paste([NSItemProvider(item: bytes as NSData, typeIdentifier: UTType.png.identifier)])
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
        try await pressButton("joinWrappedLines", in: host)
        let paragraphs = model.selectionText.split(separator: "\n", omittingEmptySubsequences: true)
        try check(paragraphs.count == 2 && paragraphs[0].contains("path stays dry") &&
                  paragraphs[1].contains("return trip takes") && clipboard.changeCount == changeCount,
                  "Join Wrapped Lines reflows both recognized paragraphs in the editable preview")
        model.copy(all: false)
        try check(clipboard.string(forType: .string) == model.selectionText,
                  "Copy Selection writes precisely the joined preview")
        try await pressButton("undoJoinWrappedLines", in: host)
        try check(model.selectionText == exact, "Undo restores the exact original selected text and line breaks")
    }
}
