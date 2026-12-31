import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The whole clipboard window, with events that are sent only to it: where the keyboard is after a click or a key, and what the
/// next key does there. The other checks have the list or the side pane on its own, and what goes wrong between them shows only
/// here. The window is far off the screen and never key.
@MainActor
enum WholeWindowChecks {
    /// The window of the check under way.
    private static var opened: ReaderStage?

    static func run(directory: URL) async throws {
        let clipboard = try hideClipboard()
        let version = clipboard.changeCount
        var failure: (any Error)?
        do { try await checkAll(directory) } catch { failure = error }
        // A pasteboard stays with the system until it is given back, so this comes also after a check has failed.
        await opened?.finish()
        let untouched = clipboard.changeCount == version
        clipboard.releaseGlobally()
        if let failure { throw failure }
        try check(untouched, "Nothing in the window wrote to the Mac's own clipboard on the way")
    }

    private static func checkAll(_ directory: URL) async throws {
        try await checkPreparing(directory.appending(path: "preparing"))
        for side in [PanelLayout.Side.left, .right] {
            try await checkCorrecting(directory.appending(path: "correcting-\(side)"), side)
            try await checkSelectedWords(directory.appending(path: "words-\(side)"), side)
            try await checkNextPicture(directory.appending(path: "next-\(side)"), side)
            try await checkClosingPane(directory.appending(path: "closing-\(side)"), side)
        }
        try await checkEdits(directory.appending(path: "edits"))
        try await checkTyping(directory.appending(path: "typing"))
        try await checkSpace(directory.appending(path: "space"))
        try await checkTab(directory.appending(path: "tab"))
        try await checkShowText(directory.appending(path: "text"))
        try await checkScrolling(directory.appending(path: "scrolling"))
        try await checkDeleting(directory.appending(path: "deleting"))
        try await checkHeldKeys(directory.appending(path: "held"))
        try await checkPlaceInList(directory.appending(path: "place"))
        try await checkResting(directory.appending(path: "resting"))
        try await checkCopying(directory.appending(path: "copying"))
        try await checkRefusedCopy(directory.appending(path: "refused"))
        try await checkSaving(directory.appending(path: "saving"))
        try await checkSpoken(directory.appending(path: "spoken"))
    }

    /// Puts a private pasteboard in the place of the Mac's clipboard for this process, as AppKit's own text views would write to
    /// the real one if a shortcut ever reached them by mistake.
    private static func hideClipboard() throws -> NSPasteboard {
        let board = NSPasteboard.forChecks()
        let answer: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
        guard let method = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)) else {
            throw CheckFailure("No clipboard to hide.")
        }
        method_setImplementation(method, imp_implementationWithBlock(answer))
        guard NSPasteboard.general === board else { throw CheckFailure("The Mac's clipboard isn't hidden.") }
        return board
    }

    /// Opens the window for the next check, with nothing but the pictures in it.
    private static func open(_ directory: URL, _ pictures: [DrawnPicture] = [], side: PanelLayout.Side = .left) async throws -> ReaderStage {
        await opened?.finish()
        let stage = try await ReaderStage(directory, pictures, layout: WindowChecks.layout(side))
        opened = stage
        stage.model.clips.start()
        try await stage.settle()
        // A click in a picture would make this process the active app.
        guard let activator: PanelActivator.Activator = descendant(of: stage.host, matching: { _ in true }) else {
            throw CheckFailure("No activator.")
        }
        NotificationCenter.default.removeObserver(activator)
        guard stage.searchHasKeyboard else { throw CheckFailure("The search isn't ready to type in.") }
        return stage
    }

    // MARK: Before the first opening

    /// A few seconds after its launch the app makes the window and draws it once, unseen.
    private static func checkPreparing(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model, layout = WindowChecks.layout(.left)
        for text in ["Kiln room", "Studio lease"] { _ = try await stage.copy(.text(text)) }
        // The stage makes what is in its own window. This is the app's window before anybody has opened it.
        stage.panel.close()
        let panel = ClipboardPanel(model: model)
        defer { panel.close() }
        // Each time the window comes or goes, whether it is clear, closed to recordings, and not open for the model.
        var unseen: [Bool] = []
        let watch = panel.observe(\.isVisible) { panel, _ in
            MainActor.assumeIsolated { unseen.append(panel.alphaValue == 0 && !server(says: kCGWindowSharingState, of: panel) && !model.isOpen) }
        }
        defer { watch.invalidate() }

        let questions = KeyboardGuard.questions
        panel.prepare(layout)
        let made = rows(in: panel.contentView)
        try check(unseen == [true, true] && !server(says: kCGWindowIsOnscreen, of: panel) && made.map(\.id) == model.rows.map(\.id),
                  "Before its first opening the window is drawn once, clear and out of other apps' recordings, and doesn't count as open")
        try check(!panel.isVisible && !model.isOpen && KeyboardGuard.questions == questions && panel.alphaValue == 1
                      && server(says: kCGWindowSharingState, of: panel),
                  "It doesn't ask for the keyboard, and afterwards it is closed and can be seen and recorded as before")

        let new = try await stage.copy(.text("Booking reference QK7F 2291"))
        panel.open(layout)
        let shown = rows(in: panel.contentView)
        try check(shown.map(\.id) == model.rows.map(\.id) && shown.first?.id == new && panel.frame == layout.window && model.isOpen,
                  "The first opening shows the rows as they are now, also one copied since")
        try check(Set(made.map(ObjectIdentifier.init)).isSubset(of: shown.map(ObjectIdentifier.init))
                      && panel.searchField?.currentEditor().map { $0 === panel.firstResponder } == true,
                  "It finds the others made already, and the search has the keyboard")

        panel.prepare(layout)
        let staysOpen = panel.isVisible && model.isOpen
        panel.close()
        unseen = []
        panel.prepare(layout)
        try check(staysOpen && unseen.isEmpty, "A window that is open, or was before, isn't drawn ahead again")

        // Right after a login macOS can have the icon somewhere else, such as at the bottom of the screen.
        let early = ClipboardPanel(model: model), visible = CGRect(x: -16000, y: -16000, width: 1352, height: 849)
        early.prepare(PanelLayout(icon: CGRect(x: -16000, y: -15984, width: 42, height: 29), visible: visible))
        try check(early.searchField == nil, "Nor is one without any room below the icon")
    }

    /// Whether the window server says yes to something about a window. Once a window's `sharingType` was changed, AppKit only says
    /// what this app itself may record, which is nothing.
    private static func server(says key: CFString, of window: NSWindow) -> Bool {
        var numbers: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: window.windowNumber)]
        let windows = CFArrayCreate(nil, &numbers, 1, nil).flatMap { CGWindowListCreateDescriptionFromArray($0) as? [[CFString: Any]] }
        return (windows?.first?[key] as? NSNumber)?.intValue ?? 0 != 0
    }

    /// The rows on view, from top to bottom.
    private static func rows(in view: NSView?) -> [RowMouseView] {
        func all(_ view: NSView) -> [RowMouseView] { (view as? RowMouseView).map { [$0] } ?? view.subviews.flatMap(all) }
        return view.map(all)?.filter { !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY } ?? []
    }

    // MARK: The keyboard between the list and the pane

    private static func checkCorrecting(_ directory: URL, _ side: PanelLayout.Side) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await open(directory, [picture], side: side)
        try await stage.open(0)
        try await stage.drag(over: try picture.place(of: "Old Quay"))
        try await stage.clickText(stage.box)
        try await stage.type("x")
        try check(stage.reader.selectionText == "xOld Quay" && stage.model.query.isEmpty && stage.panel.firstResponder === stage.box,
                  "After a drag over words, the first click in the text box lets the user correct them (pane on the \(side))")

        try await stage.drag(over: try picture.place(of: "07:10").union(picture.place(of: "10:05")))
        let cell: NSTextField? = descendant(of: stage.host) { $0.isEditable && $0.stringValue == "07:45" }
        try await stage.clickText(cell)
        try await stage.type("9")
        try check(stage.reader.tableCellText(row: 1, column: 1) == "9" && stage.model.query.isEmpty && stage.model.shown == stage.ids[0],
                  "After a drag across cells, the first click in a cell does the same (pane on the \(side))")

        // The cells and the text box take turns, and each goes with the keyboard in it.
        try await stage.key(kVK_Escape, [], "\u{1b}")
        try await stage.settle()
        try check(stage.reader.picked == .nothing && stage.searchHasKeyboard,
                  "Esc in a cell clears the cells, and the search has the keyboard again (pane on the \(side))")
        try await stage.clickText(stage.box)
        try await stage.press("selectTable")
        try await stage.settle()
        try check(stage.reader.picked == .cells && stage.searchHasKeyboard,
                  "So it has when cells take the place of the text box (pane on the \(side))")
    }

    private static func checkSelectedWords(_ directory: URL, _ side: PanelLayout.Side) async throws {
        let stage = try await open(directory, side: side)
        let text = "Harbour Ferries sail at noon\nand again at four"
        stage.model.show(try await stage.copy(.text(text)), hold: true)
        try await stage.settle()
        stage.text?.setSelectedRange(NSRange(location: 8, length: 7))
        let words = try await stage.command("c", kVK_ANSI_C)
        try check(words && stage.searchHasKeyboard && stage.board.string(forType: .string) == "Ferries",
                  "⌘C in the search copies the words selected in the text beside it (pane on the \(side))")
        stage.text?.setSelectedRange(NSRange(location: 0, length: 0))
        _ = try await stage.command("c", kVK_ANSI_C)
        try await waitUntil("the whole text", timeout: .seconds(5)) { stage.board.string(forType: .string) == text }
        try check(true, "With no words selected there it copies the whole text (pane on the \(side))")
    }

    /// Closing the pane removes the view that has the keyboard while SwiftUI still updates it, and the order isn't always the
    /// same. So this takes several tries.
    private static func checkClosingPane(_ directory: URL, _ side: PanelLayout.Side) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()], side: side)
        func close(_ round: Int) async throws {
            guard stage.model.readerHasKeyboard, !stage.searchHasKeyboard else { throw CheckFailure("The pane doesn't have the keyboard.") }
            switch round % 3 {
            case 0: try await stage.key(kVK_Escape)
            case 1: stage.model.closePane()
            default: try await stage.reopen()
            }
            try await stage.settle(0.1)
            guard stage.model.pane == .closed, stage.searchHasKeyboard else {
                throw CheckFailure("The search didn't get the keyboard in round \(round) (pane on the \(side)).")
            }
        }
        for round in 0..<9 {
            try await stage.open(0)
            if round % 4 < 2 { try await stage.click(CGPoint(x: 8, y: 8)) } else { try await stage.key(kVK_Tab) }
            try await close(round)
        }
        try check(true, "The search has the keyboard each time the pane or the window closes from inside a picture (pane on the \(side))")
        for round in 0..<3 {
            stage.model.click(stage.ids[0])
            try await waitUntil("the picture") { stage.reader.activeHistoryID == stage.ids[0] }
            stage.reader.changeMode(.transcript)
            try await waitUntil("its text") { stage.host.layoutSubtreeIfNeeded(); return stage.words != nil }
            try await stage.settle()
            try await stage.key(kVK_Tab)
            try await close(round)
        }
        try check(true, "And from inside the text in place of the picture (pane on the \(side))")
    }

    private static func checkNextPicture(_ directory: URL, _ side: PanelLayout.Side) async throws {
        let booking = try ReaderPictures.booking()
        let stage = try await open(directory, [try ReaderPictures.ferries(), booking], side: side)
        try await stage.open(0)
        try await stage.clickText(stage.box)
        try stage.clickRow(stage.ids[1])
        try await waitUntil("the other picture") { stage.reader.activeHistoryID == stage.ids[1] }
        try await stage.settle()
        _ = try await stage.command("c", kVK_ANSI_C)
        try await waitUntil("the other picture on the clipboard", timeout: .seconds(5)) { stage.board.data(forType: .png) != nil }
        let copied = stage.board.data(forType: .png).flatMap(NSBitmapImageRep.init)
        try check(stage.searchHasKeyboard && copied?.pixelsWide == booking.pixels.width,
                  "⌘C copies the picture whose row was clicked, also when the text box had the keyboard before (pane on the \(side))")
    }

    private static func checkEdits(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.booking()])
        let model = stage.model, id = try await stage.copy(.text("Harbour Ferries"))
        func edit(_ letters: String) async throws {
            model.edit(id)
            try await stage.settle()
            stage.text?.setSelectedRange(NSRange(location: 0, length: 0))
            try await stage.type(letters)
            guard stage.text?.text.hasPrefix(letters) == true else { throw CheckFailure("The text can't be edited.") }
        }
        try await edit("One ")
        stage.panel.close()
        try check(!model.isOpen && model.clips.text(of: id) == "One Harbour Ferries", "Closing the window saves a text that is being edited")

        try await stage.reopen()
        try await edit("Two ")
        try stage.clickRow(stage.ids[0])
        try await stage.settle()
        try check(model.shown == stage.ids[0] && model.clips.text(of: id) == "Two One Harbour Ferries", "So does a click on another row")

        let same = try await stage.copy(.text("2 Two One Harbour Ferries"))
        try await edit("2 ")
        try stage.clickRow(same)
        try await waitUntil("the copied text") { stage.board.string(forType: .string) == "2 Two One Harbour Ferries" }
        stage.panel.close()
        try check(model.clips.text(of: id) == "2 Two One Harbour Ferries" && model.clips.clips.count == 1,
                  "A click on a row that says the same as the edited text copies it, and one of the two rows goes")
        try await stage.reopen()
        model.clips.edit(id, text: "Two One Harbour Ferries")

        try await edit("Three ")
        try await stage.key(kVK_Escape, [], "\u{1b}")
        try await stage.settle()
        try check(model.shown == id && model.editing == nil && model.clips.text(of: id) == "Two One Harbour Ferries"
                      && stage.text?.text == "Two One Harbour Ferries" && stage.searchHasKeyboard,
                  "Esc throws the edit away and gives the keyboard back to the search")
    }

    private static func checkTyping(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model
        _ = try await stage.copy(.text("Kiln room"))
        try await stage.open(0)
        try await stage.key(kVK_Tab)
        try await stage.type("kiln r")
        try check(model.query == "kiln r" && stage.searchHasKeyboard,
                  "What is typed in a picture goes to the search, also while the pane changes to the first result")
        model.query = ""
        try await stage.open(0)
        try await stage.clickText(stage.box)
        try await stage.type("kiln r")
        try check(model.query == "kiln r" && stage.searchHasKeyboard, "So does what is typed in the box that shows all of the text")
        model.query = ""
        try await stage.open(0)
        try await stage.clickText(stage.box)
        try await stage.key(kVK_UpArrow, [.function, .numericPad])
        try check(model.isChoosing && model.chosen == model.rows.first?.id, "The arrow keys choose a row from there")

        try await stage.open(0)
        try await stage.press("toggleTranscript")
        try await stage.clickText(stage.words)
        try await stage.key(kVK_DownArrow, [.function, .numericPad])
        try check(model.chosen == nil && stage.panel.firstResponder === stage.words, "In the text in place of the picture they stay in the text")
        try await stage.type("kiln r")
        try check(model.query == "kiln r" && stage.searchHasKeyboard, "But what is typed there goes to the search too")
    }

    private static func checkSpace(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await open(directory, [picture])
        let model = stage.model
        try await stage.open(0)
        try await stage.drag(over: try picture.place(of: "Old Quay"))
        try await stage.type(" ")
        try check(model.query.isEmpty && stage.panel.firstResponder === stage.canvas && stage.reader.selectionText == "Old Quay",
                  "Space in a picture types nothing and keeps the keyboard there")
        model.closePane()
        try await stage.settle()
        try await stage.key(kVK_UpArrow)
        try await stage.key(kVK_Space, [], " ")
        try await waitUntil("the chosen picture") { stage.reader.activeHistoryID == stage.ids[0] }
        try await stage.settle()
        try await stage.key(kVK_Tab)
        try await stage.key(kVK_Space, [], " ")
        try check(model.shown == stage.ids[0] && stage.panel.firstResponder === stage.canvas,
                  "Nor does it close a picture that was opened with Space and entered with Tab")
    }

    private static func checkTab(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model
        // With macOS's keyboard navigation on, Tab goes on to the next control instead.
        if !NSApp.isFullKeyboardAccessEnabled {
            try await stage.type("ha")
            try await stage.key(kVK_Tab, [], "\t")
            try await stage.type("r")
            try check(model.query == "har", "Tab with no pane open leaves the typed words as they are")
            model.query = ""
        }
        model.click(stage.ids[0])
        try await stage.key(kVK_Tab)
        try await waitUntil("the picture") { stage.reader.activeHistoryID == stage.ids[0] && stage.canvas != nil }
        try await stage.settle()
        try check(stage.panel.firstResponder === stage.canvas, "Tab pressed while a picture still opens goes into it")
        model.closePane()

        let file = directory.appending(path: "Studio lease.pdf")
        try Data("Studio lease".utf8).write(to: file)
        let lease = try await stage.copy(.files([file]))
        try FileManager.default.removeItem(at: file)
        model.show(lease, hold: true)
        try await waitUntil("the missing PDF") { model.pages.state == .missing }
        try await stage.key(kVK_Tab)
        try check(!model.readerHasKeyboard && stage.searchHasKeyboard, "Tab stays in the search beside a PDF that can't be shown")
        try await stage.key(kVK_DownArrow)
        try check(model.chosen == stage.ids[0], "So the arrow keys still choose a row")
    }

    private static func checkShowText(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        try await stage.open(0)
        try await stage.key(kVK_Tab)
        try await stage.press("toggleTranscript")
        try await stage.settle()
        try check(stage.words != nil && stage.panel.firstResponder === stage.words, "Show Text takes the keyboard from the picture to the text")
        try await pressButton("toggleTranscript", in: stage.host)
        stage.host.layoutSubtreeIfNeeded()
        let isBack = stage.canvas != nil && stage.panel.firstResponder === stage.canvas
        try await stage.key(kVK_RightArrow, .shift)
        try check(isBack && stage.reader.selectionText == "Harbour",
                  "Show Image takes it back, and the next arrow key selects a word")
    }

    private static func checkScrolling(_ directory: URL) async throws {
        let stage = try await open(directory)
        stage.model.show(try await stage.copy(.text((1...400).map { "Finished piece \($0)" }.joined(separator: "\n"))), hold: true)
        try await stage.settle()
        guard let text = stage.text else { throw CheckFailure("No text.") }
        try await stage.clickText(text)
        func place(after key: Int, _ character: String) async throws -> CGFloat {
            try await stage.key(key, .function, character)
            try await stage.settle(0.3)
            return text.visibleRect.minY
        }
        let down = try await place(after: kVK_PageDown, "\u{F72D}"), end = try await place(after: kVK_End, "\u{F72B}")
        let home = try await place(after: kVK_Home, "\u{F729}")
        try check(down > 100 && end > down && home < 1 && stage.panel.firstResponder === text,
                  "Page Down, End and Home scroll a long text that has the keyboard")
        try await stage.key(kVK_Tab, [], "\t")
        try check(stage.panel.firstResponder !== text, "Tab gets out of it")
    }

    // MARK: The list

    private static func checkDeleting(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model, text = try await stage.copy(.text("Booking reference QK7F 2291"))
        try await stage.key(kVK_DownArrow)
        try await stage.key(kVK_Delete, .option, "\u{7F}")
        guard model.deleted?.id == text, model.item(text) == nil else { throw CheckFailure("The row wasn't deleted.") }
        let undone = try await stage.command("z", kVK_ANSI_Z)
        try check(undone && model.deleted == nil && model.item(text) != nil, "⌘Z brings back an item deleted with ⌥⌫")

        try await stage.type("harb")
        try await waitUntil("the picture as a result") { !model.isLookingUp && model.results.map(\.id) == stage.ids }
        try await stage.open(0)
        try await stage.click(CGPoint(x: 8, y: 8))
        try await stage.key(kVK_Delete, .option, "\u{7F}")
        let deleted = model.deleted?.id
        // A picture that is really deleted takes the last dragged picture in the Mac's temporary folder with it.
        model.undoDelete()
        try check(deleted == stage.ids[0] && model.query == "harb", "⌥⌫ in a picture opened from a search deletes the picture")
    }

    private static func checkHeldKeys(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model, clips = model.clips
        for text in ["Kiln room", "Studio lease", "Booking reference QK7F 2291"] { _ = try await stage.copy(.text(text)) }
        func hold(_ key: Int, _ character: String) async throws {
            for turn in 0..<4 { try await stage.key(key, .option, character, isRepeat: turn > 0) }
        }
        guard let first = model.rows.first?.id else { throw CheckFailure("No rows.") }
        model.show(first, hold: true)
        try await stage.type("booking ref")
        try await hold(kVK_Delete, "\u{7F}")
        try check(model.query.isEmpty && model.deleted == nil, "⌥⌫ held to clear the search stops there and deletes nothing")
        model.closePane()
        try await stage.key(kVK_DownArrow)
        try await hold(kVK_Delete, "\u{7F}")
        try check(model.deleted?.id == first && clips.clips.count == 3, "Held on a chosen row, it deletes that row only")
        // The next row is chosen now.
        guard let next = model.chosen else { throw CheckFailure("No row is chosen.") }
        try await stage.type("kiln")
        try await stage.key(kVK_DownArrow)
        guard model.results.count == 1 else { throw CheckFailure("The search found something else.") }
        try await hold(kVK_Delete, "\u{7F}")
        try check(model.query == "kiln" && model.results.isEmpty && model.deleted != nil, "Held on the only result, it leaves the search alone")
        model.undoDelete()
        model.query = ""
        while model.chosen != next { try await stage.key(kVK_DownArrow) }
        try await hold(kVK_ANSI_P, "π")
        try check(model.pinnedItems.map(\.id) == [next] && model.query.isEmpty, "⌥P held in the search pins once")
        try await stage.open(0)
        try await stage.key(kVK_Tab)
        try await hold(kVK_ANSI_P, "π")
        try check(stage.panel.firstResponder === stage.canvas && model.pinnedItems.map(\.id) == [stage.ids[0], next], "And so it does in the picture")
    }

    private static func checkPlaceInList(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries()])
        let model = stage.model
        // Half of them are newer than the picture.
        for number in (0..<60).reversed() {
            model.clips.add(.text("Harbour ferries trip \(number)"), at: Date().addingTimeInterval(number < 30 ? 1 : -1000 - Double(number)), limit: 200)
        }
        model.query = "ferries"
        try await waitUntil("all results") { !model.isLookingUp && model.results.count == 61 }
        try await stage.settle()
        guard let scroll = try stage.row(model.rows[0].id).enclosingScrollView else { throw CheckFailure("The list doesn't scroll.") }
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 25 * PanelMetrics.rowHeight))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await stage.settle()
        let place = scroll.contentView.bounds.minY
        try stage.clickRow(stage.ids[0])
        try await waitUntil("the picture") { stage.reader.activeHistoryID == stage.ids[0] }
        try await stage.settle()
        try await stage.key(kVK_Escape)
        try await stage.settle()
        try check(model.pane == .closed && place > 0 && scroll.contentView.bounds.minY == place,
                  "Closing a picture opened from the results leaves the list where it was scrolled to")
    }

    private static func checkResting(_ directory: URL) async throws {
        let stage = try await open(directory)
        let model = stage.model, pinned = try await stage.copy(.text("Booking reference QK7F 2291"))
        model.togglePin(pinned)
        try await stage.settle()
        try stage.point(at: pinned, x: 100)
        try stage.point(at: pinned, x: 103)
        try await stage.settle()
        // A pinned row stays under the pointer when something is copied.
        _ = try await stage.copy(.text("Kiln room"))
        try stage.point(at: pinned, x: 105)
        try await stage.settle()
        try await stage.clock.pass(ClipboardModel.openingDelay)
        try check(model.shown == pinned, "Resting on a row opens the pane, also when a copy arrives while the pointer is there")
    }

    // MARK: Copying and saving

    private static func checkCopying(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await open(directory, [picture])
        let model = stage.model, reader = stage.reader
        func title(_ button: String) -> String? { stage.button(button)?.accessibilityLabel?() }
        try await stage.open(0)
        try await stage.drag(over: try picture.place(of: "Old Quay"))
        try await stage.press("copySelection")
        let first = title("copySelection")
        try await stage.drag(over: try picture.place(of: "Skerry Island"))
        try check(first == "Copied" && title("copySelection") == "Copy Selection", "The button no longer says Copied once other words are picked")

        try await stage.drag(over: try picture.place(of: "Boarding").union(picture.place(of: "before you travel.")))
        try await stage.press("copySelection")
        guard !model.hasUncopiedWork else { throw CheckFailure("The words weren't copied.") }
        try await stage.press("joinWrappedLines")
        try check(model.hasUncopiedWork, "Joining the lines of copied words counts as work that isn't copied yet")
        try await stage.press("undoJoinWrappedLines")

        /// Comes back to a picture whose selection is still there, changes it, and presses Return.
        func copiedAfter(_ change: () async throws -> Void) async throws -> String? {
            model.closePane()
            try await stage.open(0)
            stage.board.clearContents()
            try await change()
            try await stage.key(kVK_Return)
            try await stage.settle()
            return stage.board.data(forType: .png) == nil ? stage.board.string(forType: .string) : nil
        }
        let joined = try await copiedAfter { try await stage.press("joinWrappedLines") }
        try check(joined?.hasPrefix("Boarding closes") == true && joined?.contains("\n") == false,
                  "Return copies the lines joined in a selection from an earlier visit, not the picture")
        let restored = try await copiedAfter {
            try await stage.press("clearAllFragments")
            try await stage.press("undoClearFragments")
        }
        try check(restored == joined, "So it does after Clear and Undo")

        try await stage.drag(over: try picture.place(of: "07:10").union(picture.place(of: "10:05")))
        let rows = try await copiedAfter { reader.setIncludesTableHeaders(true) }
        try check(rows == "Departs\tArrives\n07:10\t07:45\n09:30\t10:05", "And after Include headers in a table")
        try await stage.press("copyTable")
        let second = title("copyTable")
        reader.setIncludesTableHeaders(false)
        try check(second == "Copied" && title("copyTable") == "Copy Table", "The button no longer says Copied then either")

        try await stage.key(kVK_Escape)
        guard reader.picked == .nothing, model.pane == .reader else { throw CheckFailure("Esc didn't clear the cells.") }
        try await stage.press("selectTable")
        try check(reader.picked == .cells, "After Esc has cleared the cells, Table selects some again")
    }

    private static func checkRefusedCopy(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await open(directory, [picture])
        var closings = 0
        stage.model.closeWindow = { closings += 1 }
        try await stage.open(0)
        try await stage.drag(over: try picture.place(of: "Old Quay"))
        object_setClass(stage.board, TakenPasteboard.self)
        try await stage.key(kVK_Return)
        try await stage.settle()
        let saysWhy = stage.says("Couldn’t write to the clipboard. Try copying again."), saysCopied = stage.says("Copied")
        try await stage.clock.pass(ClipboardModel.rowFeedback)
        try check(saysWhy && !saysCopied && closings == 0, "When the clipboard can't be written to, Return says so and leaves the window open")
    }

    private static func checkSpoken(_ directory: URL) async throws {
        let stage = try await open(directory)
        let row = try stage.row(try await stage.copy(.text("Kiln room")))
        let place = stage.panel.convertPoint(toScreen: row.convert(CGPoint(x: 60, y: row.bounds.midY), to: nil))
        let spoken: String? = (stage.host.accessibilityHitTest(place) as AnyObject?)?.accessibilityLabel?()
        try check(spoken == "Kiln room", "macOS finds the row under the pointer, to speak it or to show it larger")
    }

    private static func checkSaving(_ directory: URL) async throws {
        let stage = try await open(directory, [try ReaderPictures.ferries(), try ReaderPictures.booking()])
        guard let panel = stage.panel as? ClipboardPanel else { throw CheckFailure("This isn't the clipboard window.") }
        var saved: [UUID] = []
        panel.savePicture = { picture, _ in saved.append(picture.id) }
        _ = try await stage.copy(.text("Kiln room"))
        let nothing = try await stage.command("s", kVK_ANSI_S)
        try await stage.key(kVK_DownArrow)
        let text = try await stage.command("s", kVK_ANSI_S)
        try check(!nothing && !text && saved.isEmpty, "⌘S saves nothing while no picture is chosen")
        try await stage.key(kVK_DownArrow)
        _ = try await stage.command("s", kVK_ANSI_S)
        try check(saved == [stage.ids[1]] && stage.model.pane == .closed, "⌘S saves the picture chosen with the arrow keys")
        try await stage.open(0)
        _ = try await stage.command("s", kVK_ANSI_S)
        try await stage.key(kVK_Tab)
        _ = try await stage.command("s", kVK_ANSI_S)
        try check(saved == [stage.ids[1], stage.ids[0], stage.ids[0]] && stage.panel.firstResponder === stage.canvas,
                  "With another picture in the pane it saves that one, also when the picture has the keyboard")
    }
}

/// The clipboard when another app takes it between clearing and writing.
private final class TakenPasteboard: NSPasteboard {
    override func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { false }
}

// MARK: - The window's parts

extension ReaderStage {
    fileprivate var search: SearchTextField? { descendant(of: host) { _ in true } }
    /// The text in the pane, and the one in place of a picture.
    fileprivate var text: ClipTextView? { descendant(of: host) { _ in true } }
    fileprivate var words: TranscriptView.TextView? { descendant(of: host) { _ in true } }

    fileprivate var searchHasKeyboard: Bool {
        guard let editor = search?.currentEditor() else { return false }
        return panel.firstResponder === editor
    }

    /// Closes the window, if it is open, and opens it again a moment later.
    fileprivate func reopen() async throws {
        panel.close()
        try await Task.sleep(for: .milliseconds(100))
        model.opened()
        panel.orderBack(nil)
        try await settle()
    }

    fileprivate func row(_ id: UUID) throws -> RowMouseView {
        host.layoutSubtreeIfNeeded()
        guard let row: RowMouseView = descendant(of: host, matching: { $0.id == id && !$0.isHiddenOrHasHiddenAncestor }) else {
            throw CheckFailure("No such row.")
        }
        return row
    }

    /// Copies something in another app.
    fileprivate func copy(_ capture: ClipCapture) async throws -> UUID {
        let before = Set(model.clips.clips.map(\.id))
        model.clips.add(capture, at: .now, limit: 200)
        guard let id = model.clips.clips.map(\.id).first(where: { !before.contains($0) }) else { throw CheckFailure("Nothing was copied.") }
        try await settle()
        return id
    }

    fileprivate func type(_ text: String) async throws {
        for letter in text { try await key(letter == " " ? kVK_Space : kVK_ANSI_A, [], String(letter)) }
    }

    fileprivate func clickRow(_ id: UUID) throws {
        let row = try row(id)
        try PanelZoomChecks.click(in: panel, at: row.convert(CGPoint(x: 60, y: row.bounds.midY), to: nil))
    }

    /// What a click on a text does first. AppKit keeps the click itself from a text in a window that isn't key.
    fileprivate func clickText(_ text: NSView?) async throws {
        guard let text, panel.makeFirstResponder(text) else { throw CheckFailure("The text can't have the keyboard.") }
        try await settle()
    }

    /// macOS tells a row itself that the pointer is over it.
    fileprivate func point(at id: UUID, x: CGFloat) throws {
        let row = try row(id)
        guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: row.convert(CGPoint(x: x, y: row.bounds.midY), to: nil), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 0, pressure: 0) else { throw CheckFailure("No mouse event.") }
        row.mouseMoved(with: event)
    }

    /// From the first letter to the last, or from the first cell to the last.
    fileprivate func drag(over words: CGRect) async throws {
        try await drag(from: CGPoint(x: words.minX + 1, y: words.minY + 10), to: CGPoint(x: words.maxX - 1, y: words.maxY - 10))
    }
}
