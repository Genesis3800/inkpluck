import AppKit
import SwiftUI

/// The list with a real window and real events, which are sent only to that window.
@MainActor
enum ListChecks {
    static func run(directory: URL) async throws {
        try checkMatches()
        try checkKeyPlaces()
        try checkTrail()
        try await checkClicks(directory.appending(path: "clicks"))
        try await checkPointing(directory.appending(path: "pointing"))
        try await checkTyping(directory.appending(path: "typing"))
        try await checkLongSearch(directory.appending(path: "long-search"))
        try await checkSearch(directory.appending(path: "search"))
        try await checkRedrawing(directory.appending(path: "redrawing"))
        try await checkMarks(directory.appending(path: "marks"))
        try await checkLongText(directory.appending(path: "long-text"))
        try await checkDragging(directory.appending(path: "dragging"))
        try await checkMovingPins(directory.appending(path: "pins"))
        try await checkStates(directory.appending(path: "states"))
        try await checkManyFiles(directory.appending(path: "many-files"))
        try await checkFilesNotAnswering(directory.appending(path: "not-answering"))
        try await checkLargeSizes(directory.appending(path: "large-sizes"))
        try await checkFailedCopy(directory.appending(path: "failed"))
        try await checkBottomBar(directory.appending(path: "bar"))
        try await checkLongList(directory.appending(path: "long"))
    }

    // MARK: Without a window

    private static func checkMatches() throws {
        func found(_ query: String, in text: String, room: Int = 24) -> SearchMatch? {
            SearchMatch(TranscriptIndex.normalize(query), in: text, room: room)
        }
        let plain = found("fERRies", in: "Harbour Ferries Old Quay")
        try check(plain?.before == "Harbour " && plain?.words == "Ferries" && plain?.after == " Old Quay",
                  "A match ignores capitals and keeps the text's own")
        try check(found("quay to", in: "Old Quay\n   to Skerry")?.words == "Quay to" && found("cafe\u{301}", in: "Un café ici")?.words == "café"
                      && found("STRASSE", in: "Die Straße")?.words == "Straße",
                  "A match goes across a line break and doesn't care how an accent or a ß is written")
        let late = found("ferries", in: String(repeating: "Finished pieces stay along the long wall. ", count: 50) + "Two ferries are out.")
        try check(late?.before.hasPrefix("…") == true && late?.before.hasSuffix("Two ") == true && late?.after == " are out."
                      && late.map { $0.before.count <= 24 } == true,
                  "A text whose match is far from its start begins with … shortly before the match")
        // Pieces that only make sense together, in every order, as text and as query.
        let odd = ["e", "\u{301}", "\u{200d}", "👩", "👩‍👩‍👧", "🇬🇧", "🇬", "\u{1112}", "\u{1161}", "ﬁ", "İ", "\u{202e}", "\r\n", " ", "ß", "\u{0}"]
        var matches = 0
        for a in odd {
            for b in odd {
                for c in odd {
                    let text = a + b + c + a, line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    for query in [a, b + c, c] where !TranscriptIndex.normalize(query).isEmpty {
                        guard let match = found(query, in: text, room: 1) else { continue }
                        matches += 1
                        let whole = (match.before + match.words + match.after).unicodeScalars
                        guard whole.first == "…" || whole.elementsEqual(line.unicodeScalars) else {
                            throw CheckFailure("A match lost part of \(text.debugDescription).")
                        }
                    }
                }
            }
        }
        try check(matches > 1000, "Odd Unicode never breaks a match")
        // The line break before a mark becomes a space, which makes one character with it.
        let word = String(repeating: "a", count: 30)
        let marks = [(word + "\n\u{301}x tail", "\u{301}x"), (word + "\t\u{301}x tail", "\u{301}x"), (word + "\n\u{93F}\u{915} more", "\u{93F}\u{915}"),
                     ("https://example.com/a/long/address/without/spaces\n\u{E34}\u{E01} more", "\u{E34}\u{E01}"), (word + "\n\u{1F3FD} more", "\u{1F3FD}")]
        try check(marks.allSatisfy { text, query in found(query, in: text).map { $0.before == "…" && $0.words == query } == true }
                      && found("\u{301}x", in: "Invoice 2026 December\n\u{301}x", room: 14)?.words == "\u{301}x",
                  "A search that begins with an accent or a vowel sign finds it at the start of a line after a long word")
        // Every row on view looks for the same search. Making its pattern takes long for a long one.
        let long = TranscriptIndex.normalize(String(repeating: "Two ferries are out of service until noon. ", count: 50))
        let started = mainThreadTime()
        let first = SearchMatch(long, in: "Harbour Ferries Old Quay", room: 24)
        let one = mainThreadTime() - started
        let rows = mainThreadTime()
        let others = (0..<100).map { SearchMatch(long, in: "Harbour Ferries \($0)", room: 24) }
        let hundred = mainThreadTime() - rows
        try check(first == nil && others.allSatisfy { $0 == nil } && hundred < one * 40,
                  "A search's pattern is made once for all the rows (\(one) for the first, \(hundred) for a hundred more)")
    }

    private static func checkKeyPlaces() throws {
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") throws -> ClipboardModel.Key? {
            ClipboardModel.Key(try event(code, flags, characters))
        }
        try check(try key(35, .option, "π") == .pin && key(18, .command, "&") == .number(1) && key(25, .command, "ç") == .number(9),
                  "Option-P and Command-1 to 9 are known by their place, whatever they type")
        try check(try key(125) == .down && key(125, .option) == nil && key(126, .shift) == nil && key(48, .shift) == nil
                      && key(0, .command, "a") == nil,
                  "Arrows with modifiers, Shift-Tab and Command-A are left to the search field")
    }

    private static func checkTrail() throws {
        var trail = PointerTrail()
        let first = trail.add(CGPoint(x: 100, y: 100), at: 1), same = trail.add(CGPoint(x: 100, y: 100), at: 1.02)
        let moved = trail.add(CGPoint(x: 110, y: 103), at: 1.04)
        try check(!first && !same && moved && trail.isHeading(to: .trailing) && !trail.isHeading(to: .leading),
                  "Moving sideways towards the side pane is told from moving away from it")
        _ = trail.add(CGPoint(x: 111, y: 160), at: 1.06)
        try check(!trail.isHeading(to: .trailing), "Moving down the list isn't moving towards the pane")
        _ = trail.add(CGPoint(x: 112, y: 160), at: 3)
        try check(!trail.isHeading(to: .trailing), "Where the pointer was seconds ago doesn't count")
    }

    // MARK: The mouse

    private static func checkClicks(_ directory: URL) async throws {
        let stage = try await Stage(directory, pictures: 1)
        defer { stage.close() }
        let model = stage.model
        let text = try stage.row("Can we move")
        try stage.click(text, wobble: 3)
        try await waitUntil("the copy") { model.copied != nil }
        try check(stage.board.string(forType: .string) == Stage.message && stage.closings == 0,
                  "A click on a text copies all of it, also when the hand moves a little")
        try await stage.settle()
        try check(stage.values.contains("Copied"), "Its row says Copied")
        try await stage.clock.pass(ClipboardModel.rowFeedback)
        try check(stage.closings == 1, "Then the window closes")

        let picture = try stage.pictureRow()
        try stage.click(picture)
        try check(model.shown == picture.id && model.isHeld && stage.closings == 1,
                  "A click on a picture opens it in the pane and keeps it there")
        model.closePane()

        var lifted = 0
        stage.mouse.beginDrag = { _, _, _, _ in lifted += 1 }
        let version = stage.board.changeCount
        try stage.press(text, dragging: 6)
        try await waitUntil("the item to lift off") { lifted == 1 }
        try await stage.settle()
        try check(stage.board.changeCount == version && model.copied == nil && model.isDragging,
                  "Moving more than 4 points lifts the item, and isn't a click")
        stage.mouse.drag?.ended(dropped: false)

        func titles(_ row: RowMouseView) throws -> [String] {
            guard let menu = row.menu(for: try stage.event(.rightMouseDown, row)) else { throw CheckFailure("No menu.") }
            return menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        }
        try check(try titles(text) == ["Copy", "Copy as Plain Text", "Edit…", "-", "Pin", "Delete"]
                      && titles(picture) == ["Copy Image", "Copy All Text", "Save Image…", "-", "Pin", "Delete"]
                      && titles(stage.row("Studio lease.pdf")) == ["Copy File", "Open", "Show in Finder", "Copy Path", "-", "Pin", "Delete"]
                      && titles(stage.row("https://harbourferries")) == ["Copy Link", "Open in Browser", "-", "Pin", "Delete"],
                  "A right-click offers what fits a text, a picture, a file and a link")
        let menu = text.menu(for: try stage.event(.rightMouseDown, text))
        menu?.performActionForItem(at: 4)
        try await waitUntil("the pin") { model.pinnedItems.map(\.id) == [text.id] }
        try await stage.settle()
        try check(try titles(stage.row("Can we move")).contains("Unpin"),
                  "Choosing Pin in the menu pins the item, and the menu then offers Unpin")

        // The row's own button lies above the part of the row that a click copies from.
        let pinned = try stage.row("Can we move")
        try stage.move(to: pinned, x: 100)
        try stage.move(to: pinned, x: 104)
        try await stage.settle()
        let button = CGPoint(x: pinned.bounds.maxX - 19, y: pinned.bounds.midY)
        let label = CGPoint(x: 60, y: pinned.bounds.midY)
        try check(stage.view(at: pinned.convert(button, to: nil)) !== pinned && stage.view(at: pinned.convert(label, to: nil)) === pinned,
                  "Under the pointer a row gets its own buttons, and the rest of it still takes the click")
        try PanelZoomChecks.click(in: stage.panel, at: pinned.convert(button, to: nil))
        try await waitUntil("unpinning") { model.pinnedItems.isEmpty }
        try check(stage.board.changeCount == version, "The pin button unpins without copying")
    }

    private static func checkPointing(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model
        let first = try stage.row("Can we move"), second = try stage.row("https://harbourferries"), third = try stage.row("Studio lease.pdf")
        try stage.move(to: first, x: 100)
        try await stage.clock.pass(2)
        try check(model.shown == nil && stage.mouse.hovered == first.id,
                  "A pointer that already lies on a row when the window opens opens nothing")
        try stage.move(to: first, x: 103)
        try await stage.settle()
        try await stage.clock.pass(ClipboardModel.openingDelay)
        try check(model.shown == first.id, "Once it has moved, resting on the row opens the pane")

        // The pane is on the right. The way there leads across another row.
        try stage.move(to: second, x: 110)
        try stage.move(to: second, x: 150)
        try await stage.settle()
        try await stage.clock.pass(ClipboardModel.changingDelay)
        try check(model.shown == first.id, "Rows crossed on the way to the pane don't change it")
        try await Task.sleep(for: .milliseconds(350))
        try await stage.clock.pass(ClipboardModel.changingDelay)
        try check(model.shown == second.id, "A row the pointer stops on does")

        // Long enough later that the sideways movement is forgotten.
        try await Task.sleep(for: .milliseconds(150))
        try stage.move(to: third, x: 152)
        try await stage.settle()
        try stage.move(to: third, x: third.bounds.maxX - 19)
        try await stage.clock.pass(ClipboardModel.changingDelay)
        try check(model.shown == second.id && stage.mouse.hovered == third.id, "On a row's own buttons nothing opens")
        try await Task.sleep(for: .milliseconds(150))
        try stage.move(to: third, x: 120)
        try await stage.settle()
        third.mouseExited(with: try stage.event(.mouseMoved, third))
        try await stage.clock.pass(ClipboardModel.changingDelay)
        try check(model.shown == second.id && stage.mouse.hovered == nil, "Leaving the rows in time keeps the pane as it is")
    }

    // MARK: The keyboard

    private static func checkTyping(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model, panel = stage.panel
        guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor else {
            throw CheckFailure("The search field isn't ready to type in.")
        }
        try check(true, "The search has the keyboard when the window opens")
        editor.insertText("zzz", replacementRange: editor.selectedRange())
        try await stage.settle()
        editor.insertText("ferries", replacementRange: NSRange(location: 0, length: 3))
        try await waitUntil("results") { model.results.count == 2 }
        try await stage.settle()
        try check(model.query == "ferries" && panel.firstResponder === editor && editor.selectedRange() == NSRange(location: 7, length: 0),
                  "Typing searches, and the same field keeps the keyboard when the results come and go")
        try stage.key(49, " ")
        try check(model.query == "ferries " && model.shown == nil, "Space types a space while a search is typed")

        let first = model.chosen
        try stage.key(125)
        try check(first == model.results[0].id && model.chosen == model.results[1].id && editor.string == "ferries ",
                  "The first result is chosen, and the down arrow chooses the next")
        try stage.key(49, " ")
        try check(model.shown == model.chosen && editor.string == "ferries ", "Space then shows it in the pane")
        try stage.key(53, "\u{1b}")
        try await stage.settle()
        try check(model.shown == nil && model.query == "ferries " && panel.firstResponder === editor, "Esc closes the pane first")
        try stage.key(53, "\u{1b}")
        try await stage.settle()
        try check(model.query.isEmpty && editor.string.isEmpty && stage.closings == 0, "Then it clears the search")

        // Another view has the keyboard, as after a click in the picture.
        let other = NSTextView()
        stage.host.addSubview(other)
        guard let id = model.recentItems.first?.id else { throw CheckFailure("No items.") }
        model.show(id, hold: true)
        try await stage.settle()
        panel.makeFirstResponder(other)
        model.escape()
        try await stage.settle()
        try check((panel.firstResponder as? NSTextView)?.isFieldEditor == true,
                  "Closing the pane gives the keyboard back to the search")
        other.removeFromSuperview()

        guard let field = stage.field, let editor = field.currentEditor() as? NSTextView else { throw CheckFailure("No search field.") }
        try stage.key(35, "π", .option)
        try check(editor.string.isEmpty, "Option-P never types its letter")
        model.query = "kiln room"
        try await stage.settle()
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        try stage.key(51, "\u{7f}", .option)
        try await stage.settle()
        try check(model.query == "kiln " && model.deleted == nil, "Option-Delete removes a word while a search is typed")
        model.query = "ferries"
        try await waitUntil("results again") { model.results.count == 2 }
        try stage.key(125)
        let chosen = model.chosen
        try stage.key(51, "\u{7f}", .option)
        try check(model.deleted?.id == chosen && model.query == "ferries", "Once a row is chosen it deletes that row")
        model.undoDelete()

        model.query = ""
        try await stage.settle()
        editor.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let composing = editor.hasMarkedText()
        try stage.key(125)
        try check(composing && !model.isChoosing, "An input method that is composing text keeps the arrow keys")
        editor.unmarkText()
        model.query = ""
        try await stage.settle()

        func hasMark(_ row: RowMouseView, from left: CGFloat, width: CGFloat) -> Bool {
            stage.host.hasInk(in: CGRect(x: left < 0 ? row.bounds.maxX + left : left, y: 6, width: width, height: row.bounds.height - 12), of: row)
        }
        let link = try stage.row("https://harbour"), colour = try stage.row("#0A2EC4")
        try check(try ["Can we move", "https://harbour", "Studio lease", "#0A2EC4", "Two ferries", "Booking"].allSatisfy { hasMark(try stage.row($0), from: -34, width: 30) },
                  "The first nine rows always show their number")
        try check(hasMark(link, from: -60, width: 22) && !hasMark(colour, from: -60, width: 22), "A link's symbol has a place of its own beside it")
        try check(!hasMark(colour, from: 8, width: 22), "A row whose app nobody knows keeps the icon's place free")
        // Copying it again would move it to the top, so its file names the app instead.
        _ = try ClipStore(directory: directory.appending(path: "clips")).update(colour.id) { $0.clip.source = "com.apple.Safari" }
        stage.clips.refresh()
        try await stage.settle()
        try check(hasMark(try stage.row("#0A2EC4"), from: 8, width: 22) && stage.values.contains { $0.contains("from \u{2068}Safari") },
                  "Otherwise it shows the app's icon, and VoiceOver says the name")
        let icon = ImageRenderer(content: AppIdentity.of("com.apple.Safari").icon).cgImage
        try check(icon?.bitsPerComponent == 8, "The icon is an ordinary picture, not an HDR one")
        let booking = try stage.row("Booking")
        try check(!hasMark(booking, from: -54, width: 16), "A row has only its number at the right")
        model.togglePin(booking.id)
        model.query = "booking"
        try await waitUntil("a pinned result") { model.results.count == 2 && model.results[0].id == booking.id }
        try await stage.settle()
        let result = try stage.row("Booking")
        try check(hasMark(result, from: -54, width: 16) && hasMark(result, from: -34, width: 30), "A pinned search result shows its pin and its number, also while it is chosen")
        model.togglePin(booking.id)
        model.query = ""
        try await stage.settle()
        _ = field.performKeyEquivalent(with: try event(18, .command, "&"))
        try await waitUntil("Command-1") { model.copied == .row(model.recentItems[0].id) }
        try check(stage.board.string(forType: .string) == Stage.message, "Command-1 copies the newest item")
        try await stage.clock.pass(ClipboardModel.rowFeedback)

        let version = stage.board.changeCount
        model.show(model.recentItems[1].id)
        try await stage.settle()
        // With text selected, Command-C would write to the Mac's own clipboard, which checks never touch.
        try check(!field.performKeyEquivalent(with: try event(8, .command, "c")) &&
                  ClipboardPanel(model: model).performKeyEquivalent(with: try event(8, .command, "c")),
                  "The window takes Command-C only after everything in it has had its chance")
        try await waitUntil("Command-C") { stage.board.changeCount != version }
        try check(stage.board.string(forType: .string) == "https://harbourferries.example/bookings",
                  "Command-C copies the item in the pane when no search text is selected")
        model.query = "ferries"
        try await stage.settle()
        try check(field.performKeyEquivalent(with: try event(0, .command, "a")) && editor.selectedRange() == NSRange(location: 0, length: 7),
                  "Command-A selects the search's text without an Edit menu")
    }

    /// A long text pasted into the search field, as after a click on a large text's row and ⌘V at once. Every row on view
    /// looked for all of it, one after another, while the window couldn't be used.
    private static func checkLongSearch(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        guard let editor = stage.panel.firstResponder as? NSTextView, editor.isFieldEditor, let field = stage.field else {
            throw CheckFailure("The search field isn't ready to type in.")
        }
        let pasted = String(repeating: "The market by the old harbour opens early on weekdays and stays open late on Fridays. ", count: 2_400)
        editor.insertText(pasted, replacementRange: editor.selectedRange())
        let started = mainThreadTime()
        stage.host.layoutSubtreeIfNeeded()
        let took = mainThreadTime() - started
        try await stage.settle()
        let query = stage.model.query
        try check(query.count == 300 && pasted.hasPrefix(query) && field.stringValue == query && editor.string == query && took < .seconds(0.5),
                  "A long text pasted into the search is searched for by its first 300 characters, which the field shows, at once (\(took))")
    }

    private static func checkSearch(_ directory: URL) async throws {
        let stage = try await Stage(directory, pictures: 1)
        defer { stage.close() }
        let model = stage.model
        try await waitUntil("the picture's text in the index") { model.reader.historySearch?.indexedCount == 1 }
        model.query = "skerry"
        try await waitUntil("the picture as a result") { model.results.count == 1 }
        try await waitUntil("the words around the match") {
            stage.host.layoutSubtreeIfNeeded()
            return stage.values.contains { $0.hasPrefix("…") && $0.contains("Skerry Island") }
        }
        try check(true, "A picture's row shows the words around the match")
        try check(stage.spoken.contains("All") && stage.spoken.contains("Images"),
                  "The results can be limited to texts or images")
        model.filter = .text
        try await stage.settle()
        try check(stage.spoken.contains("No text matches “skerry”"), "Without a match among the texts the list says so")
        try await stage.press("Search Everything")
        try check(model.filter == .all && model.results.count == 1, "Search Everything brings the picture back")
        model.query = "glaze"
        try await waitUntil("no results") { model.results.isEmpty && model.reader.historySearch?.isSearching == false }
        try await stage.settle()
        try check(stage.spoken.contains("No matches for “glaze”") && !stage.spoken.contains("Images"),
                  "Without any match the tabs go too")
    }

    /// SwiftUI holds on to every row that was scrolled past. When each row looked up for itself which row is under the pointer,
    /// chosen or copied, every one of them was drawn again at each step of the pointer or the arrow keys.
    private static func checkRedrawing(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model
        model.query = "o"
        try await waitUntil("five results") { !model.isLookingUp && model.results.count == 5 }
        try await stage.settle()
        let ids = model.results.map(\.id)
        func row(_ index: Int) throws -> RowMouseView {
            guard let row = stage.rows.first(where: { $0.id == ids[index] }) else { throw CheckFailure("No row \(index).") }
            return row
        }
        func drawings() throws -> [Data?] { try ids.indices.map { stage.host.drawing(of: try row($0)) } }
        // During a search a row looks up the words around its match each time it is drawn. The ones kept tell which rows were.
        func drawn() -> Set<Int> {
            let kept = Mirror(reflecting: model).children.first { $0.label == "rowMatches" }?.value
            let rows = (kept as? [UUID: (text: String, room: Int, match: SearchMatch?)]).map { Set($0.keys) } ?? []
            return Set(ids.indices.filter { rows.contains(ids[$0]) })
        }
        var looks: [String] = [], counts: [String] = []
        func step(_ name: String, _ concerned: Set<Int>, drawing: Set<Int>? = nil, _ change: () async throws -> Void) async throws {
            let before = try drawings()
            // Another search's words make the rows forget theirs.
            _ = model.rowMatch(UUID(), query: "\u{1}", in: "", room: 0)
            try await change()
            stage.host.layoutSubtreeIfNeeded()
            let after = try drawings(), again = drawn()
            if Set(ids.indices.filter { before[$0] != after[$0] }) != concerned { looks.append(name) }
            if again != drawing ?? concerned { counts.append("\(name) \(again.count) of \(ids.count)") }
        }
        try await step("the pointer on a row", [1]) { try stage.move(to: try row(1), x: 100) }
        try await step("the pointer on the next row", [1, 2]) { try stage.move(to: try row(2), x: 100) }
        let left = try row(2)
        try await step("the pointer gone", [2]) { left.mouseExited(with: try stage.event(.mouseMoved, left)) }
        try await step("Down", [0, 1]) { try stage.key(125) }
        try await step("a pin's line", [3]) { stage.mouse.pinGap = PinGap(row: ids[3], isBelow: false, above: ids[3]) }
        try await step("no pin's line", [3]) { stage.mouse.pinGap = nil }
        try await step("the side pane", [4]) { model.show(ids[4], hold: true) }
        try await step("the side pane closed", [4]) { model.closePane() }
        try FileManager.default.removeItem(at: stage.file)
        try await step("a file that is gone", [2]) {
            model.copyAndClose(ids[2])
            try await waitUntil("the missing file") { model.missing.contains(ids[2]) }
        }
        // A row that says Copied shows no words to look up.
        try await step("a copy", [0], drawing: []) {
            model.copyAndClose(ids[0])
            try await waitUntil("the copy") { model.copied != nil }
        }
        func not(_ list: [String]) -> String { list.isEmpty ? "" : " (not so for \(list.joined(separator: ", ")))" }
        try check(looks.isEmpty && stage.values.contains("Copied") && stage.values.contains("File missing"),
                  "The pointer, the arrow keys, a pin's line, the side pane, a missing file and a copy change only the rows they concern"
                      + not(looks))
        try check(counts.isEmpty, "Only those rows are drawn again" + not(counts))
    }

    /// Each letter typed drew the next words' marks on the last results first, which the next results replaced a moment later.
    private static func checkMarks(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model
        model.query = "ferries"
        try await waitUntil("two results") { !model.isLookingUp && model.results.count == 2 }
        try await stage.settle()
        let ids = model.results.map(\.id)
        func drawings(of ids: [UUID]) throws -> [Data?] {
            try ids.map { id in
                guard let row = stage.rows.first(where: { $0.id == id }) else { throw CheckFailure("No row for a result.") }
                return stage.host.drawing(of: row)
            }
        }
        let marked = try drawings(of: ids)
        model.query = "harbour"
        stage.host.layoutSubtreeIfNeeded()
        let waiting = model.isLookingUp, typed = try drawings(of: ids)
        try check(waiting && typed == marked, "While the next results are on their way, the rows keep the marks of the results on view")
        try await waitUntil("the next result") { !model.isLookingUp }
        try await stage.settle()
        try check(model.results.map(\.id) == [ids[0]] && (try drawings(of: [ids[0]])) != [marked[0]], "Then the rows mark the new words")
    }

    private static func checkLongText(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model
        // From one step to the next, one thing changes or nothing does.
        let id = UUID(), near = "Finished pieces stay along the long wall. The kiln key"
        let far = String(repeating: "Finished pieces stay along the long wall. ", count: 50) + "The kiln"
        let asked = [("kiln", near, 24), ("kiln", near, 24), ("kiln", near, 14), ("kiln", "No key", 14), ("kiln", far, 14),
                     ("key", far, 14), ("key", near, 14)]
        try check(asked.allSatisfy { model.rowMatch(id, query: $0.0, in: $0.1, room: $0.2) == SearchMatch($0.0, in: $0.1, room: $0.2) },
                  "A row keeps its match only while the query, its text and its room stay the same")
        let transcript = String(repeating: "Finished pieces stay along the long wall. ", count: 10_000) + "The kiln", start = mainThreadTime()
        let match = model.rowMatch(id, query: "kiln", in: transcript, room: 14), first = mainThreadTime() - start
        let isSame = (1...20).allSatisfy { _ in model.rowMatch(id, query: "kiln", in: transcript, room: 14) == match }
        let next = mainThreadTime() - start - first
        try check(match != nil && isSame && next < first, "A picture's long text is searched once for a row that is drawn 21 times (\(first), then \(next))")

        stage.clips.add(.text(far), at: Date(), limit: 200)
        model.query = "kiln"
        try await waitUntil("the long text as a result") { model.results.count == 1 }
        try await stage.settle()
        let row = try stage.row("Finished pieces")
        // The title fills the row. The few words around the match leave the right half of it empty.
        func hasInk(from left: CGFloat) -> Bool {
            stage.host.hasInk(in: CGRect(x: left, y: 6, width: 80, height: row.bounds.height - 12), of: row)
        }
        try await waitUntil("the words around the match") {
            stage.host.layoutSubtreeIfNeeded()
            return hasInk(from: 40) && !hasInk(from: 180)
        }
        try check(true, "A long text's row shows the words around a match that is further on than its title goes")
    }

    // MARK: Dragging

    private static func checkDragging(_ directory: URL) async throws {
        let stage = try await Stage(directory, pictures: 2)
        defer { stage.close() }
        let model = stage.model
        let drop = NSPasteboard.forChecks()
        defer { drop.releaseGlobally() }
        func dropped(_ row: RowMouseView) async throws -> NSPasteboard {
            guard let item = model.item(row.id) else { throw CheckFailure("No item.") }
            let contents = await DragContents(item, in: model)
            drop.clearContents()
            guard drop.writeObjects(contents.writers) else { throw CheckFailure("Nothing to drag.") }
            return drop
        }
        try check(try await dropped(stage.row("Can we move")).string(forType: .string) == Stage.message,
                  "A dragged text is the whole text")
        let link = try await dropped(stage.row("https://harbourferries"))
        try check(link.string(forType: .string) == "https://harbourferries.example/bookings"
                      && link.string(forType: .URL) == "https://harbourferries.example/bookings", "A dragged link is a text and an address")
        let file = try await dropped(stage.row("Studio lease.pdf")).readObjects(forClasses: [NSURL.self]) as? [URL]
        try check(file?.map(\.lastPathComponent) == ["Studio lease.pdf"], "A dragged file is the file itself")
        let picture = try stage.pictureRow()
        let image = try await dropped(picture)
        let url = (image.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
        let name = PictureFile.name(for: model.item(picture.id)?.date ?? .now)
        try check(url?.lastPathComponent == name && url.flatMap { NSImage(contentsOf: $0) } != nil
                      && image.data(forType: .png).flatMap { NSImage(data: $0) } != nil,
                  "A dragged picture is a PNG file with a readable name, and a PNG")
        var parts = DateComponents(year: 2026, month: 12, day: 16, hour: 9, minute: 5)
        parts.calendar = Calendar(identifier: .gregorian)
        try check(parts.date.map(PictureFile.name) == "Image 2026-12-16 at 09.05.png",
                  "A picture's file is named after the moment it was copied")

        for scheme in [ColorScheme.light, .dark] {
            guard let item = model.item(picture.id), let card = DragCard.image(of: item, colorScheme: scheme, scale: 1)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let alpha = NSBitmapImageRep(cgImage: card).colorAt(x: Int(DragCard.margin) + 6, y: card.height / 2)?.alphaComponent
            else { throw CheckFailure("No card.") }
            try check(alpha > 0.9, "The dragged card hides what is behind it, as it isn't glass")
        }
        var lifted: (items: [NSDraggingItem], drag: ItemDrag)?
        stage.mouse.beginDrag = { _, items, _, drag in lifted = (items, drag) }
        let text = try stage.row("Can we move")
        model.show(text.id)
        try stage.press(text, dragging: 12)
        try await waitUntil("the item to lift off") { lifted != nil }
        guard let drag = lifted?.drag, let card = lifted?.items.first?.draggingFrame else { throw CheckFailure("No drag.") }
        try check(model.isDragging && model.shown == nil && card.width > 200 && card.width < 360,
                  "Lifting an item closes the pane and shows its card")
        drag.ended(dropped: false)
        try check(stage.closings == 0 && !model.isDragging, "A refused item leaves the window open")
        guard let textItem = model.item(text.id) else { throw CheckFailure("No text.") }
        stage.mouse.drag = ItemDrag(textItem, files: [], mouse: stage.mouse, window: stage.panel)
        model.dragStarted()
        stage.mouse.drag?.ended(dropped: true)
        try check(stage.closings == 1, "A successful drop closes the window")

        lifted = nil
        try stage.press(picture, dragging: 12, releasing: true)
        try await stage.settle()
        try await Task.sleep(for: .milliseconds(300))
        try check(lifted == nil && !model.isDragging, "An item whose button is let go before it is ready stays in its row")

        let again = try await dropped(picture).readObjects(forClasses: [NSURL.self]) as? [URL]
        guard let copy = again?.first, let other = model.recentItems.last(where: \.isImage), other.id != picture.id
        else { throw CheckFailure("No file or no other picture.") }
        guard let date = model.item(picture.id)?.date,
              let late = await PictureFile.temporary(HistoryEntry(id: other.id, date: date, thumbnail: nil), from: model.reader),
              case let replaced = !FileManager.default.fileExists(atPath: copy.path),
              let copy = await PictureFile.temporary(HistoryEntry(id: picture.id, date: date, thumbnail: nil), from: model.reader)
        else { throw CheckFailure("No file for another drag.") }
        try check(replaced && late.lastPathComponent == copy.lastPathComponent && late != copy,
                  "An app that reads a dragged picture late never gets another one copied in the same minute")
        model.delete(other.id)
        model.commitDeletion()
        try await waitUntil("the other picture to leave") { model.reader.historyEntries.map(\.id) == [picture.id] }
        try check(FileManager.default.fileExists(atPath: copy.path), "Deleting another picture leaves the file of the dragged one")
        model.delete(picture.id)
        let isKept = FileManager.default.fileExists(atPath: copy.path)
        model.commitDeletion()
        try check(isKept, "The file made for a drag stays while Undo can bring its picture back")
        try await waitUntil("the file made for the drag to go with its picture") { !FileManager.default.fileExists(atPath: copy.path) }
    }

    private static func checkMovingPins(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model, mouse = stage.mouse
        let names = ["Can we move", "https://harbourferries", "Studio lease.pdf", "Booking"]
        var ids: [UUID] = []
        for name in names { ids.append(try stage.row(name).id) }
        for (index, id) in ids.enumerated() { stage.clips.setPin(Double(index), for: id) }
        try await waitUntil("four pins") { model.pinnedItems.map(\.id) == ids }
        try await stage.settle()
        try check(stage.spoken.contains("Show all 4 pinned") && stage.rows.filter { model.item($0.id)?.pin != nil }.count == 3,
                  "Only three of four pins are on view")

        func frame(_ index: Int) throws -> NSRect {
            let row = try stage.row(names[index])
            return stage.panel.convertToScreen(row.convert(row.bounds, to: nil))
        }
        func drag(_ index: Int, to point: NSPoint) throws {
            guard let item = model.item(try stage.row(names[index]).id) else { throw CheckFailure("No pin.") }
            let drag = ItemDrag(item, files: [], mouse: mouse, window: stage.panel)
            mouse.drag = drag
            drag.moved(to: point)
        }
        let x = try frame(0).midX
        try drag(0, to: CGPoint(x: x, y: try frame(0).midY - 4))
        try check(mouse.pinGap == nil, "A pin held over its own place shows no line")
        try drag(0, to: CGPoint(x: x, y: try frame(1).minY - 2))
        try check(mouse.pinGap == PinGap(row: ids[2], isBelow: false, above: ids[2]),
                  "Between two pins the line shows where it would go")
        mouse.drag?.ended(dropped: false)
        try await waitUntil("the new order") { model.pinnedItems.map(\.id) == [ids[1], ids[0], ids[2], ids[3]] }
        try check(mouse.pinGap == nil && stage.closings == 0, "Letting go moves the pin there")

        try await stage.settle()
        try drag(1, to: CGPoint(x: x, y: try frame(2).minY + 1))
        try check(mouse.pinGap == PinGap(row: ids[2], isBelow: true, above: ids[3]),
                  "Below the last pin on view it goes above the hidden ones")
        mouse.drag?.ended(dropped: false)
        try await waitUntil("the second order") { model.pinnedItems.map(\.id) == [ids[0], ids[2], ids[1], ids[3]] }

        try await stage.settle()
        try drag(0, to: CGPoint(x: x, y: stage.panel.frame.minY + 60))
        try check(mouse.pinGap == nil, "Far below the pins nothing would move")
        try drag(0, to: CGPoint(x: stage.panel.frame.maxX + 40, y: try frame(1).minY))
        try check(mouse.pinGap == nil, "Outside the window the pin goes to another app instead")
        mouse.drag?.ended(dropped: false)
        try check(model.pinnedItems.map(\.id) == [ids[0], ids[2], ids[1], ids[3]], "Then the pins keep their order")
    }

    // MARK: What the list says

    private static func checkStates(_ directory: URL) async throws {
        func shortened(_ name: String) -> Text.TruncationMode { .middle(unlessIn: name) }
        try check(shortened("Studio lease, signed.pdf") == .middle && shortened("報告\u{FFFC}\u{FFFC}.pdf") == .tail
                      && shortened("\u{200C}報告\u{200C}\u{200C}.pdf") == .tail,
                  "Names are shortened in the middle, except those that macOS 26 can't shorten there")
        let empty = try await Stage(directory.appending(path: "empty"), filled: false)
        defer { empty.close() }
        let wait = "Getting your pictures ready…"
        try check(empty.spokenAtFirst.contains(wait) && !empty.spoken.contains(wait),
                  "Until the saved pictures have been read, a line says that they are coming")
        func saysToResume() -> Bool { empty.spoken.contains("Choose Resume below to save what you copy.") }
        try check(empty.spoken.contains("Nothing copied yet") && !saysToResume(), "An empty list says what to do")
        empty.model.setPaused(true)
        try await waitUntil("pausing") { empty.model.isPaused }
        try await empty.settle()
        try check(empty.spoken.contains("Paused, not saving copies") && saysToResume(),
                  "While Inkpluck is paused the bottom bar says so, and the empty list says how to go on")
        await empty.model.reader.setAutomaticCollection(false, pausedUntil: .now + 900)
        try await empty.settle()
        let text = empty.model.reader.pauseText
        try check(text.hasPrefix("Paused until ") && empty.spoken.contains(text), "With an end it says when that is")
        try await empty.press("Resume")
        try await waitUntil("resuming") { !empty.model.isPaused }

        let stage = try await Stage(directory.appending(path: "filled"))
        defer { stage.close() }
        let file = try stage.row("Studio lease.pdf")
        try FileManager.default.removeItem(at: stage.file)
        stage.model.closed()
        try await stage.settle()
        stage.model.opened()
        try await waitUntil("the missing file") {
            stage.host.layoutSubtreeIfNeeded()
            return stage.values.contains("File missing")
        }
        try check(true, "A file that is gone says File missing without being clicked")
        stage.model.delete(file.id)
        try await stage.settle()
        try check(stage.spoken.contains("Deleted") && !stage.rows.contains { $0.id == file.id }, "Deleting a row offers it back")
        try await stage.press("Undo")
        try await stage.settle()
        try check(!stage.spoken.contains("Deleted") && stage.rows.contains { $0.id == file.id }, "Undo brings it back")

        let several = ["Rota.txt", "Floor plan.pdf", "Open weekend.txt"].map { directory.appending(path: $0) }
        for url in several { try Data(count: 400).write(to: url) }
        stage.clips.add(.files(several), at: .now, limit: 200)
        await stage.clips.finish()
        for (file, words) in zip(several, ["1 file missing", "2 files missing"]) {
            try FileManager.default.removeItem(at: file)
            stage.model.closed()
            try await stage.settle()
            stage.model.opened()
            try await waitUntil(words, timeout: .seconds(5)) {
                stage.host.layoutSubtreeIfNeeded()
                return stage.values.contains(words)
            }
        }
        try check(true, "A row of several files says how many of them are missing")

        // Without a history Inkpluck can't see the clipboard either.
        let blocked = try await Stage(directory.appending(path: "blocked"), hasPictures: false)
        defer { blocked.close() }
        try check(blocked.spoken.contains("Inkpluck can’t see what you copy") && blocked.spoken.contains("Open Clipboard Settings")
                      && !blocked.rows.isEmpty,
                  "When macOS blocks Inkpluck the saved items stay in view, with a line below them")
        let alone = try await Stage(directory.appending(path: "alone"), filled: false, hasPictures: false)
        defer { alone.close() }
        try check(alone.spoken.contains("Find Paste from Other Apps, and choose Allow for Inkpluck."),
                  "With an empty list it explains what to allow")
    }

    /// Looking for each of a row's files at every opening keeps the disk busy for as long as there are files.
    private static func checkManyFiles(_ directory: URL) async throws {
        let stage = try await Stage(directory.appending(path: "stage"), filled: false)
        defer { stage.close() }
        let folder = directory.appending(path: "Scans"), files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        func make(_ name: String) throws -> URL {
            let url = folder.appending(path: name)
            try Data(count: 100).write(to: url)
            return url
        }
        let few = try ["Rota.txt", "Floor plan.pdf"].map(make)
        let many = try (0...100).map { try make(String(format: "Scan %03d.pdf", $0)) }
        stage.clips.add(.files(few), at: .now - 10, limit: 200)
        stage.clips.add(.files(many), at: .now, limit: 200)
        await stage.clips.finish()
        try await stage.settle()
        guard let fewRow = stage.clips.clips.first(where: { $0.files.count == few.count })?.id,
              let manyRow = stage.clips.clips.first(where: { $0.files.count == many.count })?.id else { throw CheckFailure("The copied files aren't there.") }
        @MainActor func title(_ id: UUID) -> String { stage.clips.clips.first { $0.id == id }?.title ?? "" }
        // A look at a renamed file gives its row the new name.
        try files.moveItem(at: few[0], to: folder.appending(path: "Rota for March.txt"))
        try files.moveItem(at: many[0], to: folder.appending(path: "Scan of the lease.pdf"))
        stage.model.closed()
        try await stage.settle()
        stage.model.opened()
        try await waitUntil("the few files to be looked at") { title(fewRow).hasPrefix("Rota for March.txt") }
        // After anything that was asked before.
        _ = await stage.clips.fileStates(of: fewRow)
        stage.clips.refresh()
        try check(title(manyRow).hasPrefix("Scan 000.pdf"), "Opening the window doesn't look for each of more than 100 copied files")
        stage.model.click(manyRow)
        try await waitUntil("the many files to be looked at") { title(manyRow).hasPrefix("Scan of the lease.pdf") }
        try check(true, "They are looked for when they are used")
    }

    /// A copied file that stops answering, as on a server that hangs, holds up the looks at other files. A click on one of them
    /// gives up after a few seconds, and its row says to try again, without taking the file for missing. So does the pane of a PDF
    /// whose look gives up. Once the files answer, the next look at them takes the words away.
    private static func checkFilesNotAnswering(_ directory: URL) async throws {
        let gate = FileGate(holding: "On the server.txt")
        defer { gate.open() }
        let stage = try await Stage(directory.appending(path: "stage"), beforeLooking: { gate.look(at: $0) })
        defer { stage.close() }
        let model = stage.model
        let server = directory.appending(path: "On the server.txt"), plan = directory.appending(path: "Kiln plan.pdf")
        let pair = [directory.appending(path: "Rota.txt"), directory.appending(path: "Glaze list.txt")]
        for url in pair + [server] { try Data(count: 100).write(to: url) }
        try PDFChecks.makePDF([CGSize(width: 400, height: 600)], at: plan)
        stage.clips.add(.files(pair), at: .now - 0.2, limit: 200)
        stage.clips.add(.files([plan]), at: .now - 0.1, limit: 200)
        stage.clips.add(.files([server]), at: .now, limit: 200)
        try await stage.settle()
        let lease = try stage.row("Studio lease.pdf").id, rota = try stage.row("Rota.txt").id, kiln = try stage.row("Kiln plan.pdf").id
        model.click(lease)
        model.click(rota)
        // As when the pointer rests on the PDF's row.
        model.show(kiln, hold: true)
        try await waitUntil("the looks to give up", timeout: .seconds(15)) {
            model.notAnswering == [lease, rota] && model.pages.state != .opening
        }
        try await stage.settle()
        try check(model.notAnswering == [lease, rota] && stage.values.contains("Try again") && model.missing.isEmpty && model.copied == nil
                      && stage.closings == 0 && !stage.values.contains("File missing"),
                  "A click on a file that waits for one that doesn't answer gives up, and its row says Try again, not File missing")
        try check(try stage.row("Studio lease.pdf").buttonsWidth == stage.row("On the server.txt").buttonsWidth, "The row keeps its buttons")

        guard let clip = model.item(lease)?.clip, let both = model.item(rota)?.clip else { throw CheckFailure("The rows of the files are gone.") }
        func says(_ text: String, in window: PanelWindow) -> Bool {
            window.host.layoutSubtreeIfNeeded()
            func search(_ element: AnyObject) -> Bool {
                // SwiftUI's elements answer to the selector only.
                let value = element.perform?(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
                return value == text || (element.accessibilityChildren?() ?? []).contains { search($0 as AnyObject) }
            }
            return search(window.host)
        }
        let pane = PanelWindow(TextPane(model: model, clip: clip), width: PanelMetrics.textPaneWidth)
        defer { pane.close() }
        try await waitUntil("the pane's buttons") { ["Show in Finder", "Open", "Copy Path"].allSatisfy(pane.hasElement) }
        try check(says("This took too long. Try again.", in: pane) && !says("File missing", in: pane),
                  "Its side pane says that this took too long and to try again, and keeps Show in Finder, Open and Copy Path")
        let names = PanelWindow(TextPane(model: model, clip: both), width: PanelMetrics.textPaneWidth)
        defer { names.close() }
        try await waitUntil("the names' buttons") { names.hasElement(labelled: "Show in Finder") }
        try check(says("Rota.txt, Try again", in: names) && says("Glaze list.txt, Try again", in: names),
                  "In a pane of several files, each name says Try again")
        let reader = PanelWindow(ReaderPane(model: model), width: PanelMetrics.readerPaneWidth)
        defer { reader.close() }
        try? await waitUntil("the PDF's buttons", timeout: .seconds(5)) { ["Show in Finder", "Copy File"].allSatisfy(reader.hasElement) }
        try check(["Show in Finder", "Copy File"].allSatisfy(reader.hasElement) && says("This took too long. Try again.", in: reader)
                      && !says("File missing", in: reader),
                  "The pane of a PDF whose look gives up says so too, not File missing, and keeps Show in Finder and Copy File")

        gate.open()
        // A pane looks at its files as it opens, and this time they answer.
        let again = [clip, both].map { PanelWindow(TextPane(model: model, clip: $0), width: PanelMetrics.textPaneWidth) }
        defer { again.forEach { $0.close() } }
        try? await waitUntil("the panes' looks", timeout: .seconds(10)) { model.notAnswering.isEmpty }
        try await stage.settle()
        try check(!stage.values.contains("Try again")
                      && [pane, names].allSatisfy { !says("This took too long. Try again.", in: $0) && !says("Rota.txt, Try again", in: $0) },
                  "Once the files answer, a pane's own look takes the words away, there and from the rows")
        model.copyShown()
        try? await waitUntil("the PDF", timeout: .seconds(10)) { model.copied == .shown && model.pages.state == .ready }
        let copiedPDF = stage.board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        try check(copiedPDF.map(\.lastPathComponent) == ["Kiln plan.pdf"] && model.pages.state == .ready
                      && !says("This took too long. Try again.", in: reader),
                  "Then Copy File copies the PDF, which opens in its pane")
        model.click(lease)
        try await waitUntil("the copy", timeout: .seconds(10)) { model.copied == .row(lease) }
        let copied = stage.board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        try check(copied.map(\.lastPathComponent) == ["Studio lease.pdf"] && model.notAnswering.isEmpty,
                  "Once the files answer, the next click copies")
    }

    /// A size near the largest number comes only from an index that was changed by hand. A row that adds two of them must not
    /// stop Inkpluck.
    private static func checkLargeSizes(_ directory: URL) async throws {
        let folders = try ["Open studio photos", "Kiln logs"].map { name in
            let folder = directory.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 100).write(to: folder.appending(path: "one.txt"))
            return folder
        }
        let store = directory.appending(path: "stage/clips"), saved = ClipHistory(store: ClipStore(directory: store))
        saved.start()
        saved.add(.files(folders), at: .now, limit: 200)
        try await waitUntil("the folders' sizes") { saved.clips[0].files.allSatisfy { $0.byteCount == 100 } }
        // A looked-at folder keeps its size, so the row shows what the index says.
        _ = try ClipStore(directory: store).update(saved.clips[0].id) {
            for index in $0.clip.files.indices { $0.clip.files[index].byteCount = .max }
        }
        await saved.finish()
        let stage = try await Stage(directory.appending(path: "stage"), filled: false)
        defer { stage.close() }
        let size = Int64.max.formatted(.byteCount(style: .file))
        try await waitUntil("the row's size") {
            stage.host.layoutSubtreeIfNeeded()
            return stage.values.contains(size)
        }
        try check(true, "The list opens with a row of files whose sizes add up past the largest number, and the row shows the largest")
    }

    private static func checkFailedCopy(_ directory: URL) async throws {
        let stage = try await Stage(directory, pictures: 1)
        defer { stage.close() }
        let model = stage.model, picture = try stage.pictureRow().id
        let image = directory.appending(path: "history/entry-\(picture)/image.png")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: image.path)
        model.copyAndClose(picture)
        try await waitUntil("the failure") { model.reader.historyNotice != nil }
        try await stage.settle()
        func says() -> Bool { stage.spoken.contains { $0.hasPrefix("Couldn’t copy this picture.") } }
        try check(says() && model.copied == nil && stage.closings == 0,
                  "A picture that can't be copied says why above the bottom bar, and the window stays")
        model.closed()
        model.opened()
        try await stage.settle()
        try check(!says(), "The line is gone when the window opens again")
    }

    private static func checkBottomBar(_ directory: URL) async throws {
        /// A menu button tells only its tooltip here, not its name.
        func find(_ role: NSAccessibility.Role, _ name: String? = nil, in element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == role, name == nil || element.accessibilityLabel?() == name || element.accessibilityHelp?() == name {
                return element
            }
            return (element.accessibilityChildren?() ?? []).lazy.compactMap { find(role, name, in: $0 as AnyObject) }.first
        }
        func place(_ element: AnyObject?) -> CGRect? { element?.accessibilityFrame?().integral }
        let usual = try await Stage(directory.appending(path: "usual"), filled: false)
        defer { usual.close() }
        let offered = try await Stage(directory.appending(path: "offered"), filled: false, actions: WindowActions(updates: StandInUpdates()))
        defer { offered.close() }
        let more = "Settings, updates and more", pauseMenu = "Pause saving copies"
        let menu = find(.menuButton, more, in: usual.host), pause = find(.menuButton, pauseMenu, in: usual.host)
        let arrow = "Inkpluck 9.9 is available"
        try check(menu != nil && place(menu) == place(find(.menuButton, more, in: offered.host)) &&
                  pause != nil && place(pause) == place(find(.menuButton, pauseMenu, in: offered.host)) &&
                  find(.button, arrow, in: usual.host) == nil && find(.button, arrow, in: offered.host) != nil,
                  "An update shows as an arrow in the bottom bar, where nothing moves for it")
        try check(find(.button, "Pause", in: usual.host) == nil, "Pause is a menu, so a click always asks how long first")

        // Opening the menu itself would show it on the screen.
        let lengths = NSHostingMenu(rootView: PauseLengths(model: usual.model))
        lengths.update()
        try check(lengths.items.map { $0.isSeparatorItem ? "-" : $0.title } == ["For 15 Minutes", "For 1 Hour", "-", "Until I Resume"] &&
                  lengths.items.allSatisfy { $0.state == .off },
                  "Its menu has two ends and the pause without one, set apart, and nothing is ticked")
        lengths.performActionForItem(at: 0)
        try await waitUntil("an end in 15 minutes") { usual.model.reader.pausedUntil.map { (14.9...16).contains($0.timeIntervalSinceNow / 60) } == true }
        try await usual.settle()
        try check(usual.model.isPaused && find(.menuButton, pauseMenu, in: usual.host) == nil &&
                  find(.menuButton, more, in: usual.host) != nil && find(.button, "Resume", in: usual.host) != nil,
                  "Once paused, the bar has only its words, Resume and the menu, and no arrow")
        usual.model.setPaused(false)
        try await waitUntil("saving again") { !usual.model.isPaused }
        lengths.update()
        try check(lengths.items.allSatisfy { $0.state == .off }, "The next pause asks the same, without a tick at the last choice")
        lengths.performActionForItem(at: 1)
        try await waitUntil("an end in an hour") { usual.model.reader.pausedUntil.map { (59.9...61).contains($0.timeIntervalSinceNow / 60) } == true }
        usual.model.setPaused(false)
        try await waitUntil("saving again") { !usual.model.isPaused }
        lengths.performActionForItem(at: 3)
        try await waitUntil("a pause without an end") { usual.model.isPaused }
        try check(usual.model.reader.pausedUntil == nil, "Until I Resume pauses without an end")

        func canBeUsed(_ element: AnyObject?) -> Bool? { element?.isAccessibilityEnabled?() }
        /// Whether a control can be used while a change of the history's settings waits for another running copy to let go of the lock.
        func canBeUsedDuringChange(_ control: () -> AnyObject?) async throws -> Bool? {
            let held = EventList(), done = DispatchSemaphore(value: 0), file = directory.appending(path: "usual/history/.lock")
            Thread.detachNewThread {
                guard let lock = try? HeldLock(file) else { return }
                held.add("held")
                done.wait()
                lock.release()
            }
            try await waitUntil("the lock") { held.all == ["held"] }
            let change = Task.immediate { await usual.model.reader.requestImageLimit(30) }
            try await usual.settle()
            let answer = canBeUsed(control())
            done.signal()
            await change.value
            try await usual.settle()
            return answer
        }
        let resumeDuring = try await canBeUsedDuringChange { find(.button, "Resume", in: usual.host) }
        let resumeAfter = canBeUsed(find(.button, "Resume", in: usual.host))
        usual.model.setPaused(false)
        try await waitUntil("saving again") { !usual.model.isPaused }
        let pauseDuring = try await canBeUsedDuringChange { find(.menuButton, pauseMenu, in: usual.host) }
        let pauseAfter = canBeUsed(find(.menuButton, pauseMenu, in: usual.host))
        try check(resumeDuring == false && resumeAfter == true && pauseDuring == false && pauseAfter == true,
                  "Neither Resume nor Pause can be used while the history's settings are being changed")

        func saysWhy() -> Bool { usual.spoken.contains { $0.hasPrefix("Couldn’t pause saving copies.") } }
        /// As on a full disk.
        func failToPause() async throws -> Bool {
            let index = directory.appending(path: "usual/history/index.json")
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
            lengths.performActionForItem(at: 0)
            try await waitUntil("the failure") { usual.model.reader.settingsError != nil }
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
            try await usual.settle()
            return !usual.model.isPaused && saysWhy()
        }
        try check(try await failToPause(), "A pause that can't be saved says so above the bottom bar, as copies are still saved")
        lengths.performActionForItem(at: 0)
        try await waitUntil("the pause after all") { usual.model.isPaused }
        try await usual.settle()
        try check(!saysWhy(), "The line goes once a pause has worked")
        usual.model.setPaused(false)
        try await waitUntil("saving again") { !usual.model.isPaused }
        let again = try await failToPause()
        usual.model.closed()
        usual.model.opened()
        try await usual.settle()
        try check(again && !saysWhy(), "Otherwise it goes when the window closes")

        // Opening the menu itself would show it on the screen.
        let commands = NSHostingMenu(rootView: MoreMenu(model: offered.model, actions: WindowActions(updates: StandInUpdates())).commands)
        commands.update()
        try check(commands.items.map { $0.isSeparatorItem ? "-" : $0.title } == ["Check for Updates…", "Settings…", "Changelogs", "About", "-", "Quit"],
                  "The menu in the bottom bar has the app's own commands and nothing about the picture")
    }

    private static func checkLongList(_ directory: URL) async throws {
        let stage = try await Stage(directory)
        defer { stage.close() }
        let model = stage.model
        for number in 1...700 {
            let date = Date().addingTimeInterval(-Double(10_000 + number))
            stage.clips.add(.text("Finished piece \(number) on the long wall"), at: date, limit: 1000)
        }
        try await waitUntil("700 more items") { model.recentItems.count > 700 }
        try await stage.settle()
        try check(stage.rows.count < 80, "Of 700 items only the rows near the window exist")
        try stage.key(126)
        try await waitUntil("the last row") { stage.rows.contains { $0.id == model.chosen && !$0.visibleRect.isEmpty } }
        try check(model.chosen == model.recentItems.last?.id, "Choosing the last row scrolls it into view")
        // The rows under the search bar can be neither seen nor clicked.
        let top = CGPoint(x: 60, y: stage.host.bounds.height - 4)
        let covered = stage.rows.contains { $0.convert($0.bounds, to: nil).contains(top) }
        try check(covered && !(stage.view(at: top) is RowMouseView), "A row under the search bar doesn't take its clicks")
        model.closed()
        try await stage.settle()
        model.opened()
        try await stage.settle()
        guard let first = model.rows.first?.id, let row = stage.rows.first(where: { $0.id == first }) else {
            throw CheckFailure("The first row isn't there.")
        }
        try check(abs(stage.host.bounds.height - row.convert(row.bounds, to: nil).maxY - 52) < 1,
                  "The list is back at its top when the window opens again")
    }

    static func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ characters: String, window: Int = 0) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            throw CheckFailure("No key event.")
        }
        return event
    }
}

extension NSView {
    /// What a part of this view looks like now.
    func drawing(of part: NSView) -> Data? {
        let frame = part.convert(part.bounds, to: self)
        guard let bitmap = bitmapImageRepForCachingDisplay(in: frame) else { return nil }
        cacheDisplay(in: frame, to: bitmap)
        return bitmap.tiffRepresentation
    }

    /// Whether anything is drawn in an area of a part of this view, going by whether all of it has one colour.
    func hasInk(in area: CGRect, of part: NSView) -> Bool {
        let frame = part.convert(area, to: self)
        guard let bitmap = bitmapImageRepForCachingDisplay(in: frame) else { return false }
        cacheDisplay(in: frame, to: bitmap)
        let first = bitmap.colorAt(x: 0, y: 0)
        return (0..<bitmap.pixelsWide).contains { x in (0..<bitmap.pixelsHigh).contains { bitmap.colorAt(x: x, y: $0) != first } }
    }
}

/// The list in a window of its own, with a few copied items and everything kept in a folder of its own.
@MainActor
private final class Stage {
    static let message = "Can we move Thursday’s review to 3:30?\nThe room is free until five, and Sam can only join after three."

    let board = NSPasteboard.forChecks()
    let clock = ManualReadingClock()
    let model: ClipboardModel
    let clips: ClipHistory
    let panel: NSPanel
    let host: NSView
    let file: URL
    private(set) var closings = 0
    /// What the list says before the saved pictures have been read.
    private(set) var spokenAtFirst: [String] = []
    /// What the window was told about dragged items.
    private let preparation = PreparationStandIn(remembered: ReadingStage.build)

    init(_ directory: URL, pictures: Int = 0, filled: Bool = true, hasPictures: Bool = true, actions: WindowActions = WindowActions(),
         beforeLooking: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appending(path: "Studio lease.pdf")
        try Data(count: 1_200_000).write(to: file)
        let store = HistoryStore(directory: directory.appending(path: "history"))
        for number in 0..<pictures {
            let pixels = try await ImageImport.decode(.bytes(Self.picture(number)))
            _ = try await store.insert(pixels, at: Date().addingTimeInterval(-100))
        }
        let words = "From 4 January 2027\nHarbour Ferries\nOld Quay to Skerry Island"
        let readers = TextReaders(document: { Self.reading(words, $0) }, liveText: nil, clock: SystemReadingClock())
        let reader = PanelModel(pasteboard: board, historyStore: hasPictures ? store : nil, readers: readers,
                                preparation: preparation.steps)
        clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips"), beforeLooking: beforeLooking))
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.startsWithNewestPicture = false
        model = ClipboardModel(reader: reader, clips: clips, preferences: preferences, pasteboard: board, clock: clock)
        panel = GestureTestPanel(contentRect: CGRect(x: -16000, y: 100, width: PanelMetrics.listWidth, height: PanelMetrics.height),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let clips = clips
        clips.start()
        try await waitUntil("the saved clips") { clips.isReady }
        if filled {
            let copies: [ClipCapture] = [.text(Self.message), .text("https://harbourferries.example/bookings"), .files([file]), .text("#0A2EC4"),
                                         .text("Two ferries are out of service until noon"), .text("Booking reference QK7F 2291")]
            for (index, copy) in copies.enumerated().reversed() { clips.add(copy, at: Date().addingTimeInterval(-Double(index + 1)), limit: 200) }
            try await waitUntil("the copied items") { clips.clips.count == copies.count }
        }
        host = NSHostingView(rootView: ListPane(model: model, actions: actions).environment(\.accessibilityEnabled, true))
        model.closeWindow = { [weak self] in self?.closings += 1 }
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        spokenAtFirst = Array(spoken)
        model.opened()
        if hasPictures { try await waitUntil("the history") { reader.historySettingsReady && reader.historyEntries.count == pictures } }
        try await settle()
    }

    func close() {
        model.closed()
        panel.orderOut(nil)
        panel.contentView = nil
        preparation.releaseAll()
        board.releaseGlobally()
    }

    func settle() async throws {
        host.layoutSubtreeIfNeeded()
        try await ReadingChecks.settle()
        host.layoutSubtreeIfNeeded()
    }

    // MARK: What is there

    /// SwiftUI keeps some rows that are gone, hidden, for later.
    var rows: [RowMouseView] { views(in: host).filter { !$0.isHiddenOrHasHiddenAncestor } }
    var field: SearchTextField? { views(in: host).first }
    /// What the rows share. There is none without rows.
    var mouse: ListMouse { rows[0].mouse }

    private func views<T: NSView>(in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(in: $0) }
    }

    func row(_ title: String) throws -> RowMouseView {
        host.layoutSubtreeIfNeeded()
        guard let row = rows.first(where: { model.item($0.id)?.clip?.title.hasPrefix(title) == true }) else {
            throw CheckFailure("No row \(title).")
        }
        return row
    }

    func pictureRow() throws -> RowMouseView {
        guard let row = rows.first(where: { model.item($0.id)?.isImage == true }) else { throw CheckFailure("No picture row.") }
        return row
    }

    func view(at point: CGPoint) -> NSView? { host.hitTest(host.superview?.convert(point, from: nil) ?? point) }

    private var elements: [AnyObject] {
        func all(_ element: AnyObject) -> [AnyObject] { [element] + (element.accessibilityChildren?() ?? []).flatMap { all($0 as AnyObject) } }
        guard let list: NSScrollView = views(in: host).first(where: { $0.className.contains("HostingScrollView") }) else { return all(host) }
        // SwiftUI scroll areas expose their contents by location rather than as accessibility children.
        let area = panel.convertToScreen(list.convert(list.bounds, to: nil))
        return all(host) + stride(from: area.maxY - 60, to: area.minY, by: -12).compactMap {
            host.accessibilityHitTest(CGPoint(x: area.midX, y: $0)) as AnyObject?
        }
    }
    /// What VoiceOver finds: texts and the names of buttons.
    var spoken: [String] {
        elements.compactMap { element in
            let value: String? = element.accessibilityRole?() == .staticText ? element.accessibilityValue?() : nil
            return value ?? element.accessibilityLabel?()
        }
    }
    var values: [String] {
        elements.compactMap { element in
            let value: String? = element.accessibilityValue?()
            return value
        }
    }

    func press(_ name: String) async throws {
        host.layoutSubtreeIfNeeded()
        let button = elements.first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == name }
        guard button?.accessibilityPerformPress?() == true else { throw CheckFailure("Could not press \(name).") }
        try await settle()
    }

    // MARK: Events for this window

    func event(_ type: NSEvent.EventType, _ row: RowMouseView, x: CGFloat = 100, by distance: CGFloat = 0) throws -> NSEvent {
        let point = row.convert(CGPoint(x: x, y: row.bounds.midY + distance), to: nil)
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
            throw CheckFailure("No mouse event.")
        }
        return event
    }

    func click(_ row: RowMouseView, wobble: CGFloat = 0) throws {
        panel.sendEvent(try event(.leftMouseDown, row))
        if wobble > 0 { panel.sendEvent(try event(.leftMouseDragged, row, by: wobble)) }
        panel.sendEvent(try event(.leftMouseUp, row, by: wobble))
    }

    func press(_ row: RowMouseView, dragging distance: CGFloat, releasing: Bool = false) throws {
        panel.sendEvent(try event(.leftMouseDown, row))
        panel.sendEvent(try event(.leftMouseDragged, row, by: distance))
        if releasing { panel.sendEvent(try event(.leftMouseUp, row, by: distance)) }
    }

    /// macOS tells a view itself that the pointer is over it.
    func move(to row: RowMouseView, x: CGFloat) throws { row.mouseMoved(with: try event(.mouseMoved, row, x: x)) }

    func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) throws {
        panel.sendEvent(try ListChecks.event(code, flags, characters, window: panel.windowNumber))
    }

    // MARK: Samples

    private static func picture(_ number: Int) throws -> Data {
        let view = Text("Harbour Ferries \(number)").font(.system(size: 40)).frame(width: 400, height: 240).background(.white)
        guard let image = ImageRenderer(content: view).cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw CheckFailure("No picture.") }
        return png
    }

    nonisolated private static func reading(_ text: String, _ pixels: CGImage) -> TextReading {
        let width = CGFloat(pixels.width) / 2 / CGFloat(text.count)
        let boxes = text.enumerated().map { letter in
            letter.element.isWhitespace ? CGRect.null : CGRect(x: 20 + CGFloat(letter.offset) * width, y: 40, width: width, height: 30)
        }
        let line = TextReading.Line(text: text, boxes: boxes, bounds: CGRect(x: 20, y: 40, width: CGFloat(text.count) * width, height: 30),
                                    direction: CGVector(dx: 1, dy: 0), wraps: false, paragraph: 0, selectable: true, start: 0)
        return TextReading(size: CGSize(width: pixels.width, height: pixels.height), text: text, lines: [line], tables: [], links: [])
    }
}
