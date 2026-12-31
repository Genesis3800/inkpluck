import AppKit
import SwiftUI

/// The side pane for texts, links, colours and files.
@MainActor
enum TextPaneChecks {
    private static let message = "Can we move Thursday’s review to 3:30? The room is free until five, and Sam can only join after three."
    private static let letter = Array(repeating: """
        Hello Maya, thank you for the revised floor plan. The larger table by the window works well, and moving the drying rack \
        behind the kiln gives us the extra metre we were missing near the door.
        """, count: 12).joined(separator: "\n\n") + "\n\nThe lift carries up to\n300 kg."

    static func run(directory: URL) async throws {
        try checkWording()
        try checkCode()
        try await checkMatches()
        try await checkSize(directory.appending(path: "size"))
        try await checkFileNames(directory.appending(path: "names"))
        try await checkPaneLooks(directory.appending(path: "pane-looks"))
        try await checkCopying(directory.appending(path: "copying"))
        try await checkEditor()
        try await checkVeryLargeTexts()
        try checkLongCharacters()
        try await checkTurnedFileNames(directory.appending(path: "turned-names"))
        try await checkHistory(directory)
    }

    // MARK: Words

    private static func checkWording() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = TimeZone(identifier: "Europe/London") ?? .gmt
        func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? .distantPast
        }
        func line(_ date: Date, pin: Double? = nil, from source: CopySource? = nil, now: Date = moment(2026, 12, 16, 10, 42)) -> String {
            Clip(id: UUID(), date: date, kind: .text, title: "", pin: pin).copiedLine(from: source?.phrase, now: now, calendar: calendar)
        }
        try check(line(moment(2026, 12, 16, 10, 31)) == "Copied today at 10:31" && line(moment(2026, 12, 15, 14, 15)) == "Copied yesterday at 14:15",
                  "The bottom line names today and yesterday")
        try check(line(moment(2026, 12, 15, 23, 59), now: moment(2026, 12, 16, 0, 1)) == "Copied yesterday at 23:59",
                  "A copy made two minutes ago, before midnight, was made yesterday")
        try check(line(moment(2026, 12, 13, 12, 38), pin: 1) == "Pinned. Copied on Sunday at 12:38", "Within a week it names the day, after Pinned")
        try check(line(moment(2026, 12, 16, 10, 31), from: "com.apple.Safari") == "Copied from \u{2068}Safari\u{2069} today at 10:31" &&
                  line(moment(2026, 12, 13, 12, 38), pin: 1, from: .otherDevice) == "Pinned. Copied from another device on Sunday at 12:38",
                  "It names the app, or another device")
        try check(line(moment(2026, 12, 9, 9, 10)) == "Copied on 9 December at 09:10", "A week ago it names the date, as the same weekday would mean today")
        try check(line(moment(2025, 12, 3, 9, 10)) == "Copied on 3 December 2025 at 09:10", "A copy from another year names the year")

        try check(CopiedFiles.details(size: 312_000_000, path: "/Users/maya/Documents/Open weekend/Open studio photos") ==
                  "312 MB, in Documents › Open weekend", "A file's place leaves out the user's own folder")
        try check(CopiedFiles.details(size: nil, path: "/Users/maya/Library/Mobile Documents/com~apple~CloudDocs/Glaze/Recipes.pdf") ==
                  "In iCloud Drive › Glaze" && CopiedFiles.details(size: 1_200_000, path: "/Volumes/Studio/Lease.pdf") == "1.2 MB, in Studio",
                  "iCloud Drive and other disks go by their own names")
    }

    private static func checkCode() throws {
        let code = "// Keep the newest pick first\nfunc add(_ item: Clip) {\n  clips.insert(item, at: 0)\n  if clips.count > limit {\n    clips.removeLast()\n  }\n}"
        try check(ClipTextView.looksLikeCode(code) && ClipTextView.looksLikeCode("{\n\t\"name\": \"Harbour Ferries\"\n}"), "Code and JSON count as code")
        try check(!ClipTextView.looksLikeCode(letter) && !ClipTextView.looksLikeCode("Unit 6, Canal Works\n14 Lock Lane\nSee you there (by the door)") &&
                  !ClipTextView.looksLikeCode("npm run build && npm run preview;"), "A letter, an address and a single line don't")
    }

    private static func checkMatches() async throws {
        let text = "The kiln room. The KILN\n  Room, and a kilnroom."
        let found = await ClipTextView.matches(of: " kiln  room ", in: text).map { (text as NSString).substring(with: $0) }
        try check(found == ["kiln room", "KILN\n  Room"], "Matches are found in any case and across a line break, as the search finds them")
        let many = await ClipTextView.matches(of: "e", in: String(repeating: "e", count: 5000))
        try check(many.count == 1000, "A letter that is everywhere is marked only so many times")
        let symbols = await ClipTextView.matches(of: "(a+b)*", in: "x = (a+b)* 2")
        try check(symbols == [NSRange(location: 4, length: 6)], "Symbols in a search stand for themselves")
    }

    // MARK: The text view

    /// A pane for a text that isn't in history, which shows its title.
    private static func window(_ text: String, width: CGFloat = PanelMetrics.textPaneWidth, query: String = "",
                               on board: NSPasteboard, model: ClipboardModel) async throws -> (window: PanelWindow, text: ClipTextView) {
        model.query = query
        let clip = Clip(id: UUID(), date: .now, kind: .text, title: text)
        let window = PanelWindow(TextPane(model: model, clip: clip), width: width)
        return (window, try await textView(in: window))
    }

    private static func textView(in window: PanelWindow) async throws -> ClipTextView {
        var found: ClipTextView?
        try await waitUntil("the pane's text") {
            window.host.layoutSubtreeIfNeeded()
            found = descendant(of: window.host) { (view: ClipTextView) in !view.string.isEmpty && view.visibleRect.height > 0 }
            return found != nil
        }
        guard let found else { throw CheckFailure("No text view.") }
        return found
    }

    private static func withModel(_ directory: URL, _ work: @MainActor (ClipboardModel, NSPasteboard) async throws -> Void) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = ClipboardModel(reader: PanelModel(pasteboard: board), clips: ClipHistory(store: ClipStore(directory: directory)),
                                   preferences: Preferences(defaults: MemoryDefaults()), pasteboard: board)
        model.openAddress = { _ in false }
        model.revealFiles = { _ in }
        try await work(model, board)
    }

    private static func checkSize(_ directory: URL) async throws {
        try await withModel(directory) { model, board in
            @MainActor func lineHeights(_ view: ClipTextView) -> Set<CGFloat> {
                var ends: [CGFloat] = []
                view.textLayoutManager?.enumerateTextLayoutFragments(from: nil, options: .ensuresLayout) { fragment in
                    ends += fragment.textLineFragments.map { fragment.layoutFragmentFrame.minY + $0.typographicBounds.maxY }
                    return ends.count < 20
                }
                return Set(zip(ends, ends.dropFirst()).map { (($1 - $0) * 2).rounded() / 2 })
            }
            let short = try await window(message, on: board, model: model)
            let height = short.text.enclosingScrollView?.frame.height ?? 0
            try check((50...65).contains(height), "Two lines take the height of two lines (\(height))")
            try check(lineHeights(short.text) == [23], "Its lines are 23 points apart")
            short.window.close()

            let long = try await window(letter, on: board, model: model)
            try check(long.text.enclosingScrollView?.frame.height == PanelMetrics.height - PanelMetrics.headerHeight - PanelMetrics.barHeight &&
                      long.text.frame.height > 1000, "A long text fills the pane and scrolls")
            long.window.close()

            let wide = try await window(letter, width: PanelMetrics.readerPaneWidth, on: board, model: model)
            try check(wide.text.textContainer?.size.width == 580, "In the reader's width the text is 580 points wide at most")
            wide.window.close()

            let code = try await window("if open {\n  ring()\n}\n\nclose() {}", on: board, model: model)
            try check(lineHeights(code.text) == [21] && code.text.font?.isFixedPitch == true, "Code is monospaced, with lines 21 points apart")
            code.window.close()

            let searched = try await window(letter, query: "to 300 KG", on: board, model: model)
            let place = (searched.text.string as NSString).range(of: "to\n300 kg")
            @MainActor func mark() -> Any? { searched.text.textStorage?.attribute(.backgroundColor, at: place.location, effectiveRange: nil) }
            try await waitUntil("the match to be marked") { mark() != nil }
            try await ReadingChecks.settle()
            try check(searched.text.visibleRect.minY > 500, "A search marks its match and scrolls to it")
            model.query = ""
            try await waitUntil("the mark to go") { mark() == nil }
            try check(true, "The mark goes when the search is cleared")
            searched.window.close()
        }
    }

    private static func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command, in window: NSWindow) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            throw CheckFailure("No key event.")
        }
        return event
    }

    private static func checkCopying(_ directory: URL) async throws {
        try await withModel(directory) { model, board in
            var closed = false
            model.closeWindow = { closed = true }
            let (window, text) = try await window(message, on: board, model: model)
            defer { window.close() }
            try check(text.isSelectable && !text.isEditable && text.enabledTextCheckingTypes == 0 && !text.isAutomaticQuoteSubstitutionEnabled &&
                      text.writingToolsBehavior == .none && text.textLayoutManager != nil, "The text can be selected, and nothing can change it")

            // The search field keeps the keyboard.
            let search = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 22))
            window.host.addSubview(search)
            window.panel.makeFirstResponder(search)
            let copy = try key("c", 8, in: window.panel)
            let before = board.changeCount
            try check(!window.panel.performKeyEquivalent(with: copy) && board.changeCount == before,
                      "⌘C with nothing selected in the text is left to the window")
            text.setSelectedRange((text.string as NSString).range(of: "Thursday’s review"))
            try check(window.panel.performKeyEquivalent(with: copy) && board.string(forType: .string) == "Thursday’s review" && !closed,
                      "⌘C copies just the selected part and leaves the window open, also while the search field has the keyboard")
            search.stringValue = "ferries"
            search.currentEditor()?.selectAll(nil)
            let later = board.changeCount
            _ = text.performKeyEquivalent(with: copy)
            try check(board.changeCount == later, "Words selected in the search field go before the text's")

            final class Catcher: NSResponder { var keys = 0; override func keyDown(with event: NSEvent) { keys += 1 } }
            let catcher = Catcher(), next = text.nextResponder
            text.nextResponder = catcher
            text.keyDown(with: try key("f", 3, [], in: window.panel))
            text.nextResponder = next
            try check(catcher.keys == 1 && text.string == message, "Typing after a click in the text goes on to the window, for the search")
        }
    }

    @Observable
    final class Stand {
        var text = "Booking reference QK7F 2291"
        var isEditing = false
        var escapes = 0
    }

    private struct EditorHost: View {
        let stand: Stand, board: NSPasteboard, editor: ClipTextEditor
        var body: some View {
            ClipText(text: stand.text, isEditing: stand.isEditing, pasteboard: board, editor: editor) { stand.escapes += 1 }
        }
    }

    /// The text view on its own, edited and then left again.
    private static func checkEditor() async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let stand = Stand(), editor = ClipTextEditor()
        let window = PanelWindow(EditorHost(stand: stand, board: board, editor: editor), width: 400)
        defer { window.close() }
        let text = try await textView(in: window)
        stand.isEditing = true
        try await waitUntil("the editor") {
            window.host.layoutSubtreeIfNeeded()
            return text.isEditable
        }
        try check(window.panel.firstResponder === text && text.enclosingScrollView?.frame.height == 660,
                  "Editing gives the text the keyboard and the whole height")
        text.insertText("New ", replacementRange: NSRange(location: 0, length: 0))
        try check(editor.view?.text == "New Booking reference QK7F 2291", "What is typed is what will be saved")
        try await ReadingChecks.settle()
        try check(window.panel.performKeyEquivalent(with: key("z", 6, in: window.panel)) && text.string == stand.text, "⌘Z undoes it")
        text.setSelectedRange(NSRange(location: 0, length: 8))
        try check(window.panel.performKeyEquivalent(with: key("x", 7, in: window.panel)) && text.string == "reference QK7F 2291" &&
                  board.string(forType: .string) == "Booking ", "⌘X cuts the selection")
        _ = window.panel.performKeyEquivalent(with: try key("x", 7, in: window.panel))
        try check(board.string(forType: .string) == "Booking ", "⌘X with nothing selected leaves the clipboard alone")
        text.cancelOperation(nil)
        try check(stand.escapes == 1, "Esc goes to the window")
        stand.isEditing = false
        try await waitUntil("the end of editing") { !text.isEditable }
        try check(text.string == stand.text && window.panel.firstResponder !== text && text.undoManager?.canUndo == false,
                  "Cancelling brings the text back and gives up the keyboard")
    }

    private static func checkVeryLargeTexts() async throws {
        let words = "Hello Maya, thank you for the revised floor plan. "
        let lines = String(repeating: words + "\n", count: 10_000_000 / (words.count + 1))
        let oneLine = String(repeating: "{\"ferry\":\"Harbour\",\"fare\":\"£9.40\"},", count: 10_000_000 / 37)
        for (name, text) in [("lines", lines), ("a single line", oneLine)] {
            let board = NSPasteboard.forChecks(), editor = ClipTextEditor()
            defer { board.releaseGlobally() }
            let started = ContinuousClock.now
            let window = PanelWindow(ClipText(text: text, pasteboard: board, editor: editor, escape: {}), width: 400)
            let view = try await textView(in: window)
            window.panel.displayIfNeeded()
            let opening = ContinuousClock.now - started
            let scrolling = ContinuousClock.now
            view.scrollRangeToVisible(NSRange(location: view.string.utf16.count / 2, length: 1))
            window.panel.displayIfNeeded()
            let scrolled = ContinuousClock.now - scrolling
            try check(opening < .seconds(1.5) && scrolled < .seconds(0.5) && view.visibleRect.minY > 10_000,
                      "10 MB of \(name) opens and scrolls without a long wait (\(opening), \(scrolled))")
            try check(view.text == text, "All of it is there")
            view.setSelectedRange(NSRange(location: 9_000, length: 30_000))
            view.copy(nil)
            let copied = board.string(forType: .string) ?? ""
            try check(copied.count > 29_000 && text.contains(copied) && !copied.contains("\u{2029}"), "Copying a part of it copies exactly what was copied")
            window.close()
        }
    }

    /// One character can be longer than a piece of a long line: a letter with thousands of accents, or an emoji with thousands
    /// of hidden characters after it.
    private static func checkLongCharacters() throws {
        let letters = String(repeating: "abcdefghij", count: 1_000)
        func marks(_ count: Int, _ mark: String = "\u{301}") -> String { String(repeating: mark, count: count) }
        let texts = ["A copied message. a" + marks(20_001) + " The end.", "a" + marks(10_001) + letters,
                     letters + letters + " x" + marks(10_001) + letters, "a" + marks(10_001, "\u{200D}") + letters,
                     "\u{1F600}" + marks(5_001, "\u{E0100}") + letters, "\u{1F3F4}" + marks(5_001, "\u{E0061}") + letters,
                     marks(8_000, "\u{1F469}\u{200D}") + "\u{1F469}", "\u{E01}" + marks(10_001, "\u{E49}") + letters,
                     "An ordinary first line.\n" + "a" + marks(20_001)]
        let alone = "a" + marks(20_001) + "\nThe next line."
        // Showing such a text could go on for ever. The checks then end here instead of waiting.
        let shown = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            guard shown.wait(timeout: .now() + 20) == .timedOut else { return }
            print("FAIL A text with a character longer than a piece was still being shown after 20 seconds.")
            fflush(stdout)
            _exit(1)
        }
        let view = ClipTextView(usingTextLayoutManager: true)
        let ink = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
        func show(_ text: String) -> ClipTextView {
            view.show(text, look: .init(isAddress: false, isCode: false, ink: ink, match: ink), query: "")
            return view
        }
        let whole = texts.allSatisfy { show($0).text == $0 }
        let inOnePiece = show(alone).string == alone
        shown.signal()
        try check(whole, "A text with a character longer than a piece is shown whole, without the pane hanging")
        try check(inOnePiece, "A line that is one such character is shown in one piece, without an empty line after it")
    }

    /// A right-to-left override can make a name seem to end in another extension than its own: this one reads "invoicepdf.command"
    /// in Finder, and "invoicednammoc.pdf" as it is.
    private static func checkTurnedFileNames(_ directory: URL) async throws {
        let name = "invoice\u{202E}fdp.command", shown = "\u{2068}invoice\u{202E}fdp\u{2069}.command"
        func clip(_ names: String...) -> Clip {
            let files = names.map { CopiedFile(name: $0, path: "/Users/maya/Downloads/" + $0) }
            return Clip(id: UUID(), date: .now, kind: .files, title: Clip.title(of: files), files: files)
        }
        let one = clip(name), several = clip(name, "Rota.txt", "Floor plan.pdf")
        try check(ClipboardItem.clip(one).spokenLabel == "File, " + shown && one.title == name
                      && ClipboardItem.clip(clip("Studio lease.pdf")).spokenLabel == "File, Studio lease.pdf"
                      && ClipboardItem.clip(clip("\u{5E9}\u{5DC}\u{5D5}\u{5DD}.pdf")).spokenLabel == "File, \u{5E9}\u{5DC}\u{5D5}\u{5DD}.pdf",
                  "A file's name with a mark that turns the text keeps its own extension at the end, and other names stay as they are")
        // A name can hold its own mark that ends a part set apart, before or after the override, or one that starts such a part,
        // and marks can follow the last dot. Each name is laid out as its row shows it, with "and 2 more" after it.
        let crafted = [("invoice\u{2069}\u{202E}fdp.command", ".command"), ("invoice\u{2069}\u{2069}\u{202E}fdp.command", ".command"),
                       ("invoice\u{202E}\u{2069}fdp.command", ".command"), ("a\u{2066}b\u{202E}fdp\u{2069}.command", ".command"),
                       ("\u{5E9}\u{5DC}\u{5D5}\u{5DD}\u{202E}x.pdf", ".pdf"), ("invoice.\u{202E}dnammoc", ".dnammoc"), ("invoice.pdf\u{202E}", ".pdf")]
        let turned = ([(name, ".command")] + crafted).compactMap { first, ending -> String? in
            let drawn = drawnOrder(clip(first, "Rota.txt", "Floor plan.pdf").shownTitle)
            return drawn.hasSuffix(ending + " and 2 more") ? nil : drawn
        }
        try check(turned.isEmpty, "So does a name with marks of its own that set a part apart, or with marks after its last dot: " +
                  "its own extension is drawn at the end as it is" + (turned.isEmpty ? "" : ", not in \(turned)"))
        let row = PanelWindow(RowLabel(item: .clip(several)), width: PanelMetrics.listWidth)
        let found = PanelWindow(RowLabel(item: .clip(one), match: SearchMatch("invoice", in: one.rowTitle, room: 14)), width: PanelMetrics.listWidth)
        defer { row.close(); found.close() }
        try await withModel(directory) { model, _ in
            let pane = PanelWindow(TextPane(model: model, clip: one), width: PanelMetrics.textPaneWidth)
            let list = PanelWindow(TextPane(model: model, clip: several), width: PanelMetrics.textPaneWidth)
            defer { pane.close(); list.close() }
            @MainActor func named(_ window: PanelWindow, _ end: String = "") -> Bool { showsText(shown + end, in: window) || showsText(name + end, in: window) }
            try await waitUntil("the names") { named(row, " and 2 more") && named(found) && named(pane) && named(list) }
            try check(showsText(shown + " and 2 more", in: row) && showsText(shown, in: found) && showsText(shown, in: pane) && showsText(shown, in: list),
                      "So it is in its row, also when a search found words in it, and in the side pane")
        }
    }

    /// The letters of a line in the order they are drawn, from left to right, without the marks that can't be seen.
    private static func drawnOrder(_ text: String) -> String {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        let units = Array(text.utf16)
        var placed: [(x: CGFloat, index: Int)] = []
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var indices = [CFIndex](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            placed += zip(positions, indices).map { ($0.x, $1) }
        }
        return String(placed.sorted { $0.x < $1.x }.compactMap { glyph -> Character? in
            guard glyph.index < units.count, let scalar = Unicode.Scalar(units[glyph.index]), scalar.properties.generalCategory != .format
            else { return nil }
            return Character(scalar)
        })
    }

    // MARK: With the history

    private static func press(_ label: String, in window: PanelWindow) async throws {
        func find(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
            return (element.accessibilityChildren?() ?? []).lazy.compactMap { find($0 as AnyObject) }.first
        }
        try await waitUntil("the button " + label) {
            window.host.layoutSubtreeIfNeeded()
            return find(window.host) != nil
        }
        guard find(window.host)?.accessibilityPerformPress?() == true else { throw CheckFailure("Could not press \(label).") }
    }

    private static func checkHistory(_ directory: URL) async throws {
        struct Host: View {
            let model: ClipboardModel, board: NSPasteboard
            var body: some View { if let clip = model.item(model.shown)?.clip { TextPane(model: model, clip: clip) } }
        }
        try await withModel(directory.appending(path: "clips")) { model, board in
            let clips = model.clips
            clips.start()
            try await waitUntil("the saved clips") { clips.isReady }
            @MainActor func add(_ capture: ClipCapture) async throws -> UUID {
                let known = Set(clips.clips.map(\.id))
                clips.add(capture, at: .now, limit: 10)
                try await waitUntil("a copy in the history") { clips.clips.contains { !known.contains($0.id) } }
                return clips.clips.first { !known.contains($0.id) }?.id ?? UUID()
            }
            let window = PanelWindow(Host(model: model, board: board), width: PanelMetrics.textPaneWidth)
            defer { window.close() }
            let whole = message + "\n" + String(repeating: "And one more line.\n", count: 300)
            let id = try await add(.text(whole))
            model.opened()
            model.show(id)
            let text = try await textView(in: window)
            try await waitUntil("the whole text") { text.string == whole }
            try check(true, "The pane shows the whole text")

            try await press("Edit", in: window)
            try await waitUntil("editing") { text.isEditable }
            text.setSelectedRange(NSRange(location: 0, length: (whole as NSString).length))
            text.insertText("Moved to 4:30", replacementRange: text.selectedRange())
            try check(window.panel.performKeyEquivalent(with: key("\r", 36, in: window.panel)) && model.editing == nil && clips.text(of: id) == "Moved to 4:30",
                      "⌘Return saves the edited text")
            try await waitUntil("the saved text") { !text.isEditable && text.string == "Moved to 4:30" }

            try await press("Edit", in: window)
            try await waitUntil("editing again") { text.isEditable }
            text.insertText("Not ", replacementRange: NSRange(location: 0, length: 0))
            try await press("Cancel", in: window)
            try await waitUntil("the old text") { text.string == "Moved to 4:30" }
            try check(clips.text(of: id) == "Moved to 4:30" && model.shown == id, "Cancel keeps the text as it was")

            try await press("Pin", in: window)
            try await waitUntil("the pin") { clips.clips.first { $0.id == id }?.pin != nil && window.hasElement(labelled: "Unpin") }
            try check(true, "Pin pins it, and the button then says Unpin")

            let file = directory.appending(path: "Floor plan.txt")
            try Data("Sample".utf8).write(to: file)
            let files = try await add(.files([file]))
            model.show(files)
            var revealed: [URL] = []
            model.revealFiles = { revealed = $0 }
            try await press("Show in Finder", in: window)
            try await waitUntil("the file in Finder") { revealed.map(\.lastPathComponent) == ["Floor plan.txt"] }
            try check(!window.hasElement(labelled: "Edit"), "A file can be shown in Finder, and not edited")
            model.closePane()
            try FileManager.default.removeItem(at: file)
            try await waitUntil("the pane to close") { !window.hasElement(labelled: "Show in Finder") }
            model.show(files)
            try await waitUntil("the file to be missing") { showsText("File missing", in: window) && !window.hasElement(labelled: "Show in Finder") }
            try check(true, "A file that is gone says File missing, without buttons to open it")

            try await press("Delete", in: window)
            try check(model.deleted?.id == files && model.shown == nil, "Delete removes it and closes the pane")
            model.closed()
            await clips.finish()
        }
    }

    /// Counts how often the pane reads a clip's whole text.
    private final class ReadingClips: ClipHistory {
        private(set) var reads = 0

        override func text(of id: UUID) -> String? {
            reads += 1
            return super.text(of: id)
        }
    }

    /// A copy of thousands of files shows the first names, and how many more there are.
    private static func checkFileNames(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let clips = ReadingClips(store: ClipStore(directory: directory))
        let model = ClipboardModel(reader: PanelModel(pasteboard: board), clips: clips, preferences: Preferences(defaults: MemoryDefaults()),
                                   pasteboard: board)
        model.openAddress = { _ in false }
        model.revealFiles = { _ in }
        func pane(_ count: Int) async throws -> PanelWindow {
            let files = (0..<count).map {
                CopiedFile(name: String(format: "Quarterly report draft %04d.txt", $0), path: "/Users/maya/Documents/Reports/\($0).txt", byteCount: 1200)
            }
            let window = PanelWindow(TextPane(model: model, clip: Clip(id: UUID(), date: .now, kind: .files, title: Clip.title(of: files), files: files)),
                                     width: PanelMetrics.textPaneWidth)
            try await waitUntil("the pane's buttons") { window.hasElement(labelled: "Show in Finder") }
            return window
        }
        func buttonTop(in window: PanelWindow) -> CGFloat? {
            func find(_ element: AnyObject) -> AnyObject? {
                if element.accessibilityLabel?() == "Show in Finder" { return element }
                return (element.accessibilityChildren?() ?? []).lazy.compactMap { find($0 as AnyObject) }.first
            }
            return find(window.host)?.accessibilityFrame?().maxY
        }

        let many = try await pane(2000)
        let names = descendant(of: many.host) { (_: NSScrollView) in true }
        try check(showsText("and \(1900.formatted()) more", in: many) && names?.documentView?.frame.height == 100 * PanelMetrics.rowHeight,
                  "Of 2,000 copied files the pane shows the first 100 names, and says how many more there are")
        let room = names?.frame.height ?? 0
        try check(room > 400, "The names take the room there is, and scroll (\(room))")
        try check(clips.reads == 0, "The pane doesn't read the whole clip, as files have no text")
        many.close()

        let two = try await pane(2), three = try await pane(3)
        guard let twoTop = buttonTop(in: two), let threeTop = buttonTop(in: three) else { throw CheckFailure("The pane's buttons aren't there.") }
        let size = Int64(1200).formatted(.byteCount(style: .file))
        try check((0..<3).allSatisfy { showsText(String(format: "Quarterly report draft %04d.txt, ", $0) + size, in: three) },
                  "VoiceOver reads a few names one by one, with their sizes, as before")
        two.close()
        three.close()
        try check(twoTop - threeTop == PanelMetrics.rowHeight, "A few names take a row each, and the buttons follow right below them")
        let fourteen = try await pane(14)
        try check((0..<14).allSatisfy { showsText(String(format: "Quarterly report draft %04d.txt, ", $0) + size, in: fourteen) },
                  "VoiceOver reads 14 names one by one too, as they fit without scrolling, as before")
        fourteen.close()
    }

    /// The pane looks only at the files whose names it shows, so that opening it on thousands of files again and again doesn't
    /// hold up a click on another file.
    private static func checkPaneLooks(_ directory: URL) async throws {
        try await withModel(directory.appending(path: "clips")) { model, board in
            let clips = model.clips
            clips.start()
            let folder = directory.appending(path: "Scans")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let scans = (0..<2000).map { folder.appending(path: String(format: "Scan %04d.pdf", $0)) }
            for scan in scans { try Data().write(to: scan) }
            let lease = folder.appending(path: "Studio lease.pdf")
            try Data(count: 100).write(to: lease)
            clips.add(.files([lease]), at: .now - 10, limit: 200)
            clips.add(.files(scans), at: .now, limit: 200)
            guard let many = clips.clips.first(where: { $0.files.count == scans.count }),
                  let one = clips.clips.first(where: { $0.files.count == 1 })?.id else { throw CheckFailure("The copied files aren't there.") }
            // The first look also waits for their bookmarks.
            _ = await clips.fileStates(of: many.id)
            let start = ContinuousClock.now
            _ = await clips.fileStates(of: many.id)
            let whole = ContinuousClock.now - start
            // As when the pointer comes back to the row again and again.
            var panes: [PanelWindow] = []
            defer { panes.forEach { $0.close() } }
            for _ in 0..<5 {
                let pane = PanelWindow(TextPane(model: model, clip: many), width: PanelMetrics.textPaneWidth)
                panes.append(pane)
                try await waitUntil("the pane's buttons") { pane.hasElement(labelled: "Show in Finder") }
            }
            // Their looks are on their way.
            try await Task.sleep(for: .milliseconds(200))
            let clicked = ContinuousClock.now
            let copied = await clips.copy(one, plain: false, to: board)
            let waited = ContinuousClock.now - clicked
            try check(copied && waited < whole,
                      "Opening the pane on 2,000 files five times doesn't hold up a click on another file (\(waited); a look at all of them \(whole))")
        }
    }

    private static func showsText(_ text: String, in window: PanelWindow) -> Bool {
        window.host.layoutSubtreeIfNeeded()
        func search(_ element: AnyObject) -> Bool {
            // SwiftUI's elements answer to the selector only.
            let value = element.perform?(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
            if value == text { return true }
            return (element.accessibilityChildren?() ?? []).contains { search($0 as AnyObject) }
        }
        return search(window.host)
    }
}
