import AppKit
import SwiftUI

/// The draft's shape before drag numbers, which earlier builds still decode.
private struct OldSelectedFragment: Codable {
    let id: UUID
    let span: FragmentSpan
    var text: String
}

private struct OldTableSelection: Codable {
    let tableID: String
    var rows: Set<Int> = []
    var columns: ClosedRange<Int>?
    var isActive = true
    var includesHeaders = false
    var edits: [Int: [Int: String]] = [:]
    var otherTableEdits: [String: [Int: [Int: String]]]?
}

private struct OldSavedSelection: Codable {
    var fragments: [OldSelectedFragment] = []
    var nativeText = ""
    var nativeRanges: [NSRange] = []
    var mode: ResultViewMode = .verify
    var preservesImageText: Bool?
    var nativePreview: String?
    var tableSelection: OldTableSelection?
}

@MainActor
private final class Announcements {
    var messages: [String] = []
}

/// Delete and forward Delete on the screenshot remove the newest selection, and ⌘Z puts it back. Every key goes through the
/// panel window, as the keyboard sends it.
@MainActor
enum DeleteSelectionChecks {
    private typealias Key = (code: UInt16, characters: String)
    private static let backspace: Key = (51, "\u{7F}")
    private static let forwardDelete: Key = (117, "\u{F728}")

    @MainActor
    private struct Stage {
        let model: PanelModel
        let panel: GestureTestPanel
        let host: NSView
        let directory: URL
        let announcements: Announcements

        func event(_ key: Key, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                               context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters,
                                               isARepeat: false, keyCode: key.code) else { throw CheckFailure("No key event.") }
            return event
        }

        func press(_ key: Key, _ flags: NSEvent.ModifierFlags = []) throws {
            panel.sendEvent(try event(key, flags))
            host.layoutSubtreeIfNeeded()
        }

        /// Whether the panel handled ⌘Z.
        func undo() throws -> Bool {
            let handled = panel.performKeyEquivalent(with: try event((6, "z"), .command))
            host.layoutSubtreeIfNeeded()
            return handled
        }

        func canvas() -> FragmentSelectionView? {
            host.layoutSubtreeIfNeeded()
            return descendant(of: host) { (_: FragmentSelectionView) in true }
        }

        func surface() -> NSImageView? {
            host.layoutSubtreeIfNeeded()
            guard let image = model.result?.image else { return nil }
            return descendant(of: host) { $0.image === image }
        }

        func fit() {
            panel.setContentSize(host.fittingSize)
            panel.setFrameOrigin(CGPoint(x: -16000, y: -16000))
            host.layoutSubtreeIfNeeded()
        }

        func stroke(from start: CGPoint, to end: CGPoint, adding: Bool = false) async throws {
            guard let image = model.result?.image, let surface = surface() else { throw CheckFailure("Missing screenshot.") }
            try await drag(in: surface, image: image, from: start, to: end, modifiers: adding ? .command : [])
        }

        /// A point on the picture, given in its pixels from the top left, in window coordinates.
        func windowPoint(_ point: CGPoint) throws -> CGPoint {
            guard let image = model.result?.image, let surface = surface() else { throw CheckFailure("Missing screenshot.") }
            let scale = min(surface.bounds.width / image.size.width, surface.bounds.height / image.size.height)
            let local = CGPoint(x: surface.bounds.midX + (point.x - image.size.width / 2) * scale,
                                y: surface.bounds.midY + (image.size.height / 2 - point.y) * scale)
            return surface.convert(local, to: nil)
        }

        /// The middle of the grey area beside the picture, in window coordinates.
        func besidePicture() throws -> CGPoint {
            host.layoutSubtreeIfNeeded()
            guard let scroll: SelectionScrollView = descendant(of: host, matching: { _ in true }),
                  let picture = scroll.documentView?.frame else { throw CheckFailure("Missing screenshot.") }
            let clip = scroll.contentView, area = clip.bounds
            if area.maxY - picture.maxY > 4 { return clip.convert(CGPoint(x: area.midX, y: (picture.maxY + area.maxY) / 2), to: nil) }
            if area.maxX - picture.maxX > 4 { return clip.convert(CGPoint(x: (picture.maxX + area.maxX) / 2, y: area.midY), to: nil) }
            throw CheckFailure("The picture fills the screenshot area, so there is no grey area beside it.")
        }

        /// A mouse click through the panel, as the mouse sends it.
        func click(at location: CGPoint, right: Bool = false) throws {
            for type: NSEvent.EventType in right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw CheckFailure("No mouse event.")
                }
                panel.sendEvent(event)
            }
            host.layoutSubtreeIfNeeded()
        }

        /// A click on an empty part of the screenshot gives it the keyboard without changing the selection.
        func focusCanvas() async throws {
            guard let size = model.result?.image.size else { throw CheckFailure("Missing screenshot.") }
            let blank = CGPoint(x: size.width - 20, y: size.height - 10)
            try await stroke(from: blank, to: blank)
            try await waitUntil("the screenshot taking the keyboard") { panel.firstResponder === canvas() }
        }

        func draftFile(_ id: UUID) -> URL { directory.appending(path: "entry-\(id.uuidString)/selection.json") }

        func open(_ id: UUID) async throws {
            model.selectHistory(id)
            try await waitUntil("reopened image") {
                guard model.activeHistoryID == id, model.result?.fragmentMap != nil, case .idle = model.phase else { return false }
                return surface() != nil
            }
        }

        var texts: [String] { model.fragments.map(\.text) }
    }

    static func run() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        let panel = GestureTestPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let stage = Stage(model: model, panel: panel, host: host, directory: directory, announcements: Announcements())

        try await collectAndOpen(try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/three-words.png")), in: model, on: board)
        try await waitUntil("three words and their letters") { model.result?.fragmentMap != nil && model.canCopyAll }
        stage.fit()
        try await waitUntil("screenshot") { stage.surface() != nil && stage.canvas() != nil }
        guard let words = model.activeHistoryID, let canvas = stage.canvas() else { throw CheckFailure("Missing three words.") }
        canvas.announce = { [announcements = stage.announcements] in announcements.messages.append($0) }
        try check(stage.surface()?.accessibilityHelp()?.hasSuffix("Press Delete to remove the latest selection.") == true,
                  "The screenshot's VoiceOver help mentions that Delete removes the latest selection")
        try await checkText(stage)

        try await collectAndOpen(try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/room-rates.png")), in: model, on: board)
        try await waitUntil("table detection and letters", timeout: .seconds(120)) {
            model.result?.fragmentMap != nil && !model.tables.isEmpty
        }
        guard let rates = model.activeHistoryID else { throw CheckFailure("Missing room rates.") }
        try await checkCells(stage)
        try await checkReopening(stage, words: words, rates: rates)
    }

    private static func checkText(_ stage: Stage) async throws {
        let model = stage.model, panel = stage.panel
        // With no selections there is no menu, so a real right-click doesn't open one.
        guard let size = model.result?.image.size else { throw CheckFailure("Missing screenshot.") }
        panel.makeFirstResponder(nil)
        try stage.click(at: try stage.windowPoint(CGPoint(x: size.width - 20, y: size.height - 10)), right: true)
        try check(panel.firstResponder === stage.canvas(), "A right-click on the screenshot gives it the keyboard, as for Remove Fragment")
        try await stage.focusCanvas()
        let unhandled = panel.unhandledKeys
        try stage.press((7, "x"))
        try check(panel.unhandledKeys == unhandled + 1, "The test panel counts a key that nothing handles")
        try stage.press(backspace)
        try stage.press(forwardDelete, .function)
        try check(model.fragments.isEmpty && panel.unhandledKeys == unhandled + 1 && stage.announcements.messages.isEmpty,
                  "With no selections, Delete and forward Delete on the screenshot do nothing and don't sound the alert")
        try check(try !stage.undo() && model.fragments.isEmpty, "With nothing removed, ⌘Z on the screenshot changes nothing")

        // Three drags, the first replacing and the others added with ⌘. Coordinates come from the fixture.
        try await stage.stroke(from: CGPoint(x: 181, y: 269), to: CGPoint(x: 319, y: 269))
        try await waitUntil("drag of WAY") { stage.texts == ["WAY"] }
        try await stage.stroke(from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69), adding: true)
        try await waitUntil("⌘-drag of KEY") { stage.texts == ["WAY", "KEY"] }
        try await stage.stroke(from: CGPoint(x: 90, y: 169), to: CGPoint(x: 330, y: 169), adding: true)
        try await waitUntil("⌘-drag of BUFFER") { stage.texts.count == 3 }
        try check(stage.texts == ["WAY", "KEY", "BUFFER"] && model.fragments.map(\.drag) == [1, 2, 3] &&
                  panel.firstResponder === stage.canvas(), "Each drag gets the next drag number and leaves the keyboard on the screenshot")
        let three = model.fragments
        try stage.press(backspace)
        try check(stage.texts == ["WAY", "KEY"], "Delete removes the newest selection")
        try stage.press(backspace)
        try check(stage.texts == ["WAY"], "Delete again removes the next newest")
        try stage.press(backspace)
        try check(model.fragments.isEmpty && stage.announcements.messages == Array(repeating: "Selection removed", count: 3) &&
                  panel.unhandledKeys == unhandled + 1, "Each press removes one selection, newest first, and VoiceOver hears it")
        try stage.press(backspace)
        try check(model.fragments.isEmpty && panel.unhandledKeys == unhandled + 1, "Delete after the last selection stays silent")
        for count in 1...3 {
            try check(try stage.undo() && model.fragments.map(\.id) == three.prefix(count).map(\.id) &&
                      model.fragments.map(\.drag) == three.prefix(count).map(\.drag),
                      "⌘Z \(count) restores the selection removed \(["last", "second to last", "first"][count - 1])")
        }
        try check(try !stage.undo() && stage.announcements.messages.suffix(3) == Array(repeating: "Selection restored", count: 3),
                  "⌘Z stops once every removal is back, and VoiceOver hears each restore")
        try stage.press(forwardDelete, .function)
        try check(stage.texts == ["WAY", "KEY"], "Forward Delete (fn-Delete) removes the newest selection like Delete")
        try check(try stage.undo() && model.fragments.map(\.id) == three.map(\.id), "⌘Z restores what forward Delete removed")

        // While a drag is in progress, Delete removes nothing.
        for (type, point) in [(NSEvent.EventType.leftMouseDown, CGPoint(x: 181, y: 269)), (.leftMouseDragged, CGPoint(x: 319, y: 269))] {
            guard let event = NSEvent.mouseEvent(with: type, location: try stage.windowPoint(point), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw CheckFailure("No mouse event.")
            }
            panel.sendEvent(event)
        }
        try stage.press(backspace)
        try check(model.fragments.map(\.id) == three.map(\.id), "Delete removes nothing while a drag is in progress")
        try stage.press((53, "\u{1B}"))

        // In Copy Preview, Delete and forward Delete edit the text and remove no selection.
        let editor = try await focusPreview(in: stage.host, showing: "WAYKEYBUFFER")
        editor.setSelectedRange(NSRange(location: 12, length: 0))
        try stage.press(backspace)
        try await waitUntil("Delete in Copy Preview") { model.selectionText == "WAYKEYBUFFE" }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try stage.press(forwardDelete, .function)
        try await waitUntil("forward Delete in Copy Preview") { model.selectionText == "AYKEYBUFFE" }
        try check(model.fragments.map(\.id) == three.map(\.id) && stage.texts == ["AY", "KEY", "BUFFE"],
                  "In Copy Preview, Delete and forward Delete edit the text and keep every selection")
        let before = stage.texts
        try previewUndo(in: panel)
        try check(model.fragments.map(\.id) == three.map(\.id) && stage.texts != before,
                  "In Copy Preview, ⌘Z still undoes the last text edit")

        // A click on the grey area beside the picture takes the keyboard from Copy Preview, so Delete removes a selection.
        let edited = model.fragments
        _ = try await focusPreview(in: stage.host, showing: model.selectionText)
        try stage.click(at: try stage.besidePicture())
        try check(panel.firstResponder === stage.canvas() && model.fragments.map(\.id) == edited.map(\.id),
                  "A click beside the picture gives the screenshot the keyboard and keeps every selection")
        try stage.press(backspace)
        try check(stage.texts == edited.prefix(2).map(\.text), "Delete after a click beside the picture removes the newest selection")
        try check(try stage.undo() && stage.texts == edited.map(\.text), "⌘Z restores a removed selection with its edited text")

        // Removing with the menu is undone the same way, in its place in the copy order. The screenshot already has the
        // keyboard, as a right-click gives it.
        try await removeFromContextMenu(1, in: stage.host, model: model, clickBadge: false)
        try check(try stage.undo() && model.fragments.map(\.id) == edited.map(\.id) && model.fragments.map(\.drag) == [1, 2, 3],
                  "⌘Z restores a selection removed with Remove Fragment in its place, with its drag number")

        guard let map = model.result?.fragmentMap, let keypad = map.word(at: CGPoint(x: 110, y: 69)),
              let buffer = map.word(at: CGPoint(x: 150, y: 169)), let airway = map.word(at: CGPoint(x: 150, y: 269)),
              let pa = map.span(in: (keypad.range.lowerBound + 3)..<(keypad.range.lowerBound + 5)) else {
            throw CheckFailure("No KEYPAD.")
        }
        try await checkPlacement(stage, keypad: keypad, pa: pa, buffer: buffer, airway: airway)

        // A ⌘-drag over earlier selections adds pieces in reading order. One press removes them all.
        let way = edited[0].span
        try stage.press(backspace)
        model.commitFragment(pa, additive: false)
        try check(try !stage.undo() && stage.texts == ["PA"], "A drag that replaces every selection clears what ⌘Z can bring back")
        model.commitFragment(way, additive: true)
        model.commitFragment(keypad, additive: true)
        let numbers = model.fragments.compactMap(\.drag)
        try check(stage.texts == ["KEY", "PA", "D", "WAY"] && numbers.count == 4 && numbers[0] == numbers[2] &&
                  numbers[1] < numbers[3] && numbers[3] < numbers[0],
                  "A ⌘-drag across a selected piece adds two pieces with one drag number")
        let edit = try await focusPreview(in: stage.host, showing: "KEYPADWAY")
        edit.insertText("Key", replacementRange: NSRange(location: 0, length: 3))
        try await waitUntil("edited KEY") { stage.texts == ["Key", "PA", "D", "WAY"] }
        let split = model.fragments
        try await stage.focusCanvas()
        try stage.press(backspace)
        try check(stage.texts == ["PA", "WAY"], "One press removes every piece of the newest drag, also when it split")
        try check(try stage.undo() && model.fragments.map(\.id) == split.map(\.id) && stage.texts == ["Key", "PA", "D", "WAY"] &&
                  model.fragments.map(\.drag) == split.map(\.drag),
                  "⌘Z restores the split drag's pieces in their places, with their edits and drag number")

        // Undoing Clear All comes before an earlier removal.
        try stage.press(backspace)
        try await pressButton("clearAllFragments", in: stage.host)
        try check(model.fragments.isEmpty && model.canUndoClearFragments, "Clear All after a removal clears the rest")
        try check(try stage.undo() && stage.texts == ["PA", "WAY"], "⌘Z on the screenshot first undoes Clear All")
        try check(try stage.undo() && model.fragments.map(\.id) == split.map(\.id), "The next ⌘Z restores the earlier removal")

        // A saved draft carries the drag numbers in a field that earlier builds ignore.
        let file = stage.draftFile(try unwrap(model.activeHistoryID))
        let data = try Data(contentsOf: file)
        let old = try JSONDecoder().decode(OldSavedSelection.self, from: data)
        try check(String(decoding: data, as: UTF8.self).contains("\"drag\":") &&
                  old.fragments.map(\.id) == split.map(\.id) && old.fragments.map(\.text) == split.map(\.text),
                  "A draft saved with drag numbers still decodes with the earlier fragment shape")

        // A removal left before another image opens can't come back there.
        model.commitFragment(try unwrap(map.word(at: CGPoint(x: 150, y: 169))), additive: true)
        try check(stage.texts == ["Key", "PA", "D", "WAY", "BUFFER"], "A ⌘-drag that touches nothing comes last")
        try stage.press(backspace)
        try check(stage.texts == ["Key", "PA", "D", "WAY"], "Delete removes the ⌘-dragged word")
    }

    /// ⌘Z puts a selection back where it would be had it stayed, also after newer ⌘-drags. Removals from before a Clear All
    /// that can no longer be undone stay gone.
    private static func checkPlacement(_ stage: Stage, keypad: FragmentSpan, pa: FragmentSpan, buffer: FragmentSpan,
                                       airway: FragmentSpan) async throws {
        let model = stage.model
        func choose(_ spans: [FragmentSpan]) {
            for (index, span) in spans.enumerated() { model.commitFragment(span, additive: index > 0) }
        }
        choose([pa, airway])
        try stage.press(backspace)
        model.commitFragment(keypad, additive: true)
        try check(stage.texts == ["KEY", "PA", "D"] && stage.undo() && stage.texts == ["KEY", "PA", "D", "AIRWAY"] &&
                  model.selectionText == "KEYPADAIRWAY",
                  "After Delete and a ⌘-drag across an earlier selection, ⌘Z puts the selection back after that drag's pieces")
        choose([pa, buffer, airway])
        try await removeFromContextMenu(1, in: stage.host, model: model, clickBadge: false)
        model.commitFragment(keypad, additive: true)
        try check(try stage.undo() && stage.texts == ["KEY", "PA", "D", "BUFFER", "AIRWAY"],
                  "After Remove Fragment and a ⌘-drag across an earlier selection, ⌘Z puts the selection back in its place")
        choose([pa, airway])
        try stage.press(backspace)
        model.commitFragment(buffer, additive: true)
        try check(try stage.undo() && stage.texts == ["PA", "AIRWAY", "BUFFER"],
                  "After Delete and a ⌘-drag elsewhere, ⌘Z puts the selection back before the newer drag")
        choose([airway, buffer, pa])
        try await removeFromContextMenu(1, in: stage.host, model: model, clickBadge: false)
        model.commitFragment(keypad, additive: true)
        try check(try stage.undo() && stage.texts == ["AIRWAY", "BUFFER", "KEY", "PA", "D"],
                  "After a ⌘-drag adds a piece just before the selection that followed a removed one, ⌘Z puts it back before that piece")
        // A ⌘-drag that joins pieces on both sides of a removed one moves them together, and the removed one stays behind them.
        guard let map = model.result?.fragmentMap,
              let key = map.span(in: keypad.range.lowerBound..<(keypad.range.lowerBound + 3)),
              let ad = map.span(in: (keypad.range.lowerBound + 4)..<keypad.range.upperBound) else {
            throw CheckFailure("KEY and AD can't be selected on their own.")
        }
        choose([key, buffer, airway, ad])
        model.removeFragment(try unwrap(model.fragments.first { $0.span.text == "AIRWAY" }?.id))
        model.commitFragment(keypad, additive: true)
        try check(try stage.undo() && stage.texts == ["KEY", "P", "AD", "BUFFER", "AIRWAY"],
                  "After a ⌘-drag joins pieces around a removed one, ⌘Z puts it back where it would have stayed")
        choose([key, buffer, ad, airway])
        model.removeFragment(try unwrap(model.fragments.first { $0.span.text == "BUFFER" }?.id))
        try stage.press(backspace)
        model.commitFragment(keypad, additive: true)
        try check(try stage.undo() && stage.undo() && stage.texts == ["KEY", "P", "AD", "BUFFER", "AIRWAY"],
                  "Two removals restored one after the other come back in their order")

        choose([keypad, airway])
        try stage.press(backspace)
        try await pressButton("clearAllFragments", in: stage.host)
        model.commitFragment(buffer, additive: true)
        try check(try !stage.undo() && stage.texts == ["BUFFER"] && !model.canUndoClearFragments,
                  "After Clear All and a ⌘-drag, ⌘Z brings back nothing removed before Clear All")
        choose([keypad, airway])
        try stage.press(backspace)
        try await pressButton("clearAllFragments", in: stage.host)
        model.changeMode(.transcript)
        model.selectNative("BUFFER", ranges: [NSRange(location: 7, length: 6)])
        model.changeMode(.verify)
        try await waitUntil("the screenshot again") { stage.surface() != nil && stage.canvas() != nil }
        try await stage.focusCanvas()
        try check(try !stage.undo() && model.fragments.isEmpty && !model.canUndoClearFragments,
                  "After Clear All and a selection in the transcript, ⌘Z brings back nothing removed before Clear All")
    }

    private static func checkCells(_ stage: Stage) async throws {
        let model = stage.model, panel = stage.panel
        guard let table = model.tables.first, table.rowBounds.count == 5 else { throw CheckFailure("Expected five table rows.") }
        try await pressButton("selectTableCells", in: stage.host)
        try await waitUntil("cell mode") { model.isSelectingCells }
        func center(_ row: Int, _ column: Int) -> CGPoint {
            let box = table.bounds(rows: row...row, columns: column...column)
            return CGPoint(x: box.midX, y: box.midY)
        }
        func select(row: Int, adding: Bool) async throws {
            let rows = model.tableSelection?.rows ?? []
            try await stage.stroke(from: center(row, 2), to: center(row, 3), adding: adding)
            try await waitUntil("cells in row \(row)") { model.tableSelection?.rows == (adding ? rows.union([row]) : [row]) }
        }
        var rows: Set<Int> { model.tableSelection?.rows ?? [] }
        // Row 4 touches row 3, so the two show as one block, but each drag stays its own.
        try await select(row: 3, adding: false)
        try await select(row: 1, adding: true)
        try await select(row: 4, adding: true)
        let drags = model.tableSelection?.rowDrags
        try check(rows == [1, 3, 4] && drags?[3] != nil && drags?[3] ?? 0 < drags?[1] ?? 0 && drags?[1] ?? 0 < drags?[4] ?? 0 &&
                  model.previewColumnIndices == [2, 3], "Each cell drag numbers the rows it adds")
        let unhandled = panel.unhandledKeys
        try stage.press(backspace)
        try check(rows == [1, 3], "In Select Cells, Delete removes the rows of the newest drag, even inside a block")
        try stage.press(backspace)
        try check(rows == [3], "Delete again removes the next newest block, not the lowest")
        try stage.press(forwardDelete, .function)
        try check(rows.isEmpty && model.isSelectingCells && !model.canCopyTable,
                  "Removing the only block clears the selection rectangle")
        try stage.press(backspace)
        try check(rows.isEmpty && panel.unhandledKeys == unhandled, "Delete with no cells selected stays silent")
        for expected in [[3], [1, 3], [1, 3, 4]] as [Set<Int>] {
            try check(try stage.undo() && rows == expected, "⌘Z restores the cells in rows \(expected.sorted())")
        }
        try check(try !stage.undo() && model.tableSelection?.rowDrags == drags && model.previewColumnIndices == [2, 3],
                  "⌘Z restores each block with its drag numbers and columns, then stops")
        let file = stage.draftFile(try unwrap(model.activeHistoryID))
        let data = try Data(contentsOf: file)
        let old = try JSONDecoder().decode(OldSavedSelection.self, from: data)
        try check(String(decoding: data, as: UTF8.self).contains("\"rowDrags\":") && old.tableSelection?.rows == [1, 3, 4],
                  "A cell draft saved with drag numbers still decodes with the earlier shape")

        // Leaving Select Cells and coming back clears what ⌘Z can bring back.
        try stage.press(backspace)
        try await pressButton("selectTableCells", in: stage.host)
        try await waitUntil("text mode") { !model.isSelectingCells }
        try await pressButton("selectTableCells", in: stage.host)
        try await waitUntil("cell mode again") { model.isSelectingCells }
        try await stage.focusCanvas()
        try check(try !stage.undo() && rows == [1, 3], "Switching between text and cells clears what ⌘Z can bring back")
        try await select(row: 4, adding: true)
        try stage.press(backspace)
        try check(rows == [1, 3], "A new ⌘-drag is the newest block")
    }

    private static func checkReopening(_ stage: Stage, words: UUID, rates: UUID) async throws {
        let model = stage.model
        var rows: Set<Int> { model.tableSelection?.rows ?? [] }
        try await stage.open(words)
        try await stage.focusCanvas()
        try check(try !stage.undo() && stage.texts == ["Key", "PA", "D", "WAY"],
                  "Opening another image clears what ⌘Z can bring back")
        try stage.press(backspace)
        try check(stage.texts == ["PA", "WAY"], "A reopened draft keeps its drag order: Delete removes the newest drag first")
        try check(try stage.undo() && stage.texts == ["Key", "PA", "D", "WAY"], "⌘Z works on the reopened image")

        try await stage.open(rates)
        try check(model.isSelectingCells && rows == [1, 3], "Select Cells and its rows come back with the image")
        try await stage.focusCanvas()
        try check(try !stage.undo() && rows == [1, 3], "Opening another image clears what ⌘Z can bring back in cells")
        try stage.press(backspace)
        try check(rows == [3], "A reopened cell draft keeps its drag order")
        try check(try stage.undo() && rows == [1, 3], "⌘Z works on reopened cells")

        // Drafts saved before drag numbers remove one piece at a time from the end.
        try stripDragNumbers(in: stage.draftFile(words))
        try await stage.open(words)
        try check(model.fragments.allSatisfy { $0.drag == nil }, "A draft without drag numbers opens")
        try await stage.focusCanvas()
        try stage.press(backspace)
        try check(stage.texts == ["Key", "PA", "D"], "Without drag numbers, Delete removes the last piece only")
        try stage.press(backspace)
        try check(stage.texts == ["Key", "PA"], "Without drag numbers, each press removes the next piece from the end")
        try check(try stage.undo() && stage.undo() && stage.texts == ["Key", "PA", "D", "WAY"],
                  "⌘Z restores pieces saved without drag numbers")
        model.commitFragment(try unwrap(model.result?.fragmentMap?.word(at: CGPoint(x: 150, y: 169))), additive: true)
        try stage.press(backspace)
        try check(stage.texts == ["Key", "PA", "D", "WAY"], "A new drag on such a draft counts as newer than its pieces")

        try stripDragNumbers(in: stage.draftFile(rates))
        try await stage.open(rates)
        try check(model.isSelectingCells && rows == [1, 3] && model.tableSelection?.rowDrags == nil,
                  "A cell draft without drag numbers opens")
        try await stage.focusCanvas()
        try stage.press(backspace)
        try check(rows == [1], "Without drag numbers, Delete removes the lowest block of cells")
    }

    /// Writes the draft as a build without drag numbers saved it.
    private static func stripDragNumbers(in file: URL) throws {
        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
            throw CheckFailure("Unreadable draft.")
        }
        if var fragments = json["fragments"] as? [[String: Any]] {
            for index in fragments.indices { fragments[index]["drag"] = nil }
            json["fragments"] = fragments
        }
        if var table = json["tableSelection"] as? [String: Any] {
            table["rowDrags"] = nil
            json["tableSelection"] = table
        }
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw CheckFailure("Missing value.") }
        return value
    }
}
