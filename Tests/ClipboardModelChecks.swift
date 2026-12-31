import AppKit
import Observation

/// Copied texts and files that live in memory. Copies and searches wait for the check when it asks for that.
@MainActor
@Observable
private final class StandInClips: ClipHistory {
    private var list: [Clip] = []
    @ObservationIgnored private var texts: [UUID: String] = [:]
    /// Files that are no longer there.
    @ObservationIgnored var gone: Set<UUID> = []
    @ObservationIgnored var holdsSearches = false
    @ObservationIgnored var holdsCopies = false
    @ObservationIgnored private(set) var searches: [(query: String, answer: CheckedContinuation<Void, Never>)] = []
    @ObservationIgnored private(set) var copies: [CheckedContinuation<Void, Never>] = []

    override var clips: [Clip] { list }

    @discardableResult
    func copied(_ text: String, at seconds: Double, kind: Clip.Kind = .text, file: CopiedFile? = nil) -> UUID {
        let known = list.first { texts[$0.id] == text }
        var clip = known ?? Clip(id: UUID(), date: .distantPast, kind: kind, title: text, files: file.map { [$0] } ?? [])
        clip.date = Date(timeIntervalSinceReferenceDate: seconds)
        texts[clip.id] = text
        replace(clip)
        return clip.id
    }

    private func replace(_ clip: Clip) { list = (list.filter { $0.id != clip.id } + [clip]).sorted { $0.date > $1.date } }
    private func change(_ id: UUID, _ change: (inout Clip) -> Void) {
        guard var clip = list.first(where: { $0.id == id }) else { return }
        change(&clip)
        replace(clip)
    }

    override func copy(_ id: UUID, plain: Bool, to pasteboard: NSPasteboard) async -> Bool {
        if holdsCopies { await withCheckedContinuation { copies.append($0) } }
        guard !gone.contains(id), let text = texts[id] else { return false }
        pasteboard.clearContents()
        pasteboard.setString(plain ? "plain " + text : text, forType: .string)
        change(id) { $0.date = Date() }
        return true
    }
    override func refresh() {}
    override func text(of id: UUID) -> String? { texts[id] }
    /// Only the text changes, as when the edit is beyond the part that the list shows.
    override func edit(_ id: UUID, text: String) { texts[id] = text }
    override func setPin(_ pin: Double?, for id: UUID, limit: Int? = nil, sparing spared: UUID? = nil) { change(id) { $0.pin = pin } }
    override func remove(_ ids: Set<UUID>) { list.removeAll { ids.contains($0.id) } }
    override func removeOld(before cutoff: Date) { list.removeAll { $0.pin == nil && $0.date < cutoff } }
    override func matches(_ normalizedQuery: String) async -> Set<UUID> {
        let found = Set(list.map(\.id).filter { TranscriptIndex.normalize(texts[$0] ?? "").contains(normalizedQuery) })
        if holdsSearches { await withCheckedContinuation { searches.append((normalizedQuery, $0)) } }
        return found
    }
    override func fileStates(of id: UUID, first count: Int = .max) async -> [FileState]? {
        if holdsCopies { await withCheckedContinuation { copies.append($0) } }
        return gone.contains(id) ? [.missing] : [.available(URL(filePath: "/Harbour/" + (texts[id] ?? "")))]
    }

    func answerLastSearch() { searches.removeLast().answer.resume() }
    func answerSearches(for query: String) {
        for search in searches where search.query == query { search.answer.resume() }
        searches.removeAll { $0.query == query }
    }
    func finishCopy() { copies.removeFirst().resume() }
}

/// The clipboard window's model over a real picture history in a temporary folder, with stand-in readers, stand-in clips and
/// a clock that only the check moves.
@MainActor
private final class Stage {
    let pictures: ReadingStage
    let clips: StandInClips
    let preferences: Preferences
    let model: ClipboardModel
    let clock = ManualReadingClock()
    private(set) var closings = 0
    var opened: [URL] = []
    var revealed: [URL] = []

    var reader: PanelModel { pictures.model }
    var board: NSPasteboard { pictures.board }
    var boardText: String? { board.string(forType: .string) }

    /// Pictures are copied at 1000, 1001 and so on.
    init(_ directory: URL, pictures count: Int = 0, liveText: ReadingStage.LiveText = .working) async throws {
        pictures = try await ReadingStage(directory, images: count, liveText: liveText)
        let defaults = MemoryDefaults()
        preferences = Preferences(defaults: defaults)
        // Many checks here are about the picture that opens with the window, which the user can turn on in Settings.
        preferences.startsWithNewestPicture = true
        clips = StandInClips(store: ClipStore(directory: directory.appending(path: "clips")))
        model = ClipboardModel(reader: pictures.model, clips: clips, preferences: preferences, pasteboard: pictures.board,
                               clock: clock)
        model.closeWindow = { [weak self] in
            self?.closings += 1
            self?.model.closed()
        }
        model.openAddress = { [weak self] in self?.opened.append($0); return true }
        model.revealFiles = { [weak self] in self?.revealed = $0 }
        let reader = pictures.model
        try await waitUntil("history") { reader?.historySettingsReady == true && reader?.historyEntries.count == count }
    }

    func open() async throws {
        model.opened()
        try await settle()
    }

    /// Lets work that is under way finish, without moving the clock.
    func settle() async throws { try await ReadingChecks.settle(0.05) }

    func pass(_ seconds: Double) async throws {
        try await settle()
        try await clock.pass(seconds)
    }

    /// Copies a picture in another app.
    func copyPicture(_ number: Int) throws {
        board.clearContents()
        guard board.setData(try ReadingStage.picture(number: number), forType: .png) else {
            throw CheckFailure("Could not copy a picture.")
        }
    }

    /// The pointer moves onto a row.
    func point(at id: UUID) {
        model.pointerDidMove()
        model.point(at: id)
    }

    func search(_ text: String) async throws {
        model.query = text
        try await waitUntil("results for \(text)") { !model.isLookingUp }
        try await settle()
    }

    /// The picture is in the reader with its words ready to select.
    func read(_ picture: Int) async throws {
        try await waitUntil("picture \(picture)") { reader.activeHistoryID == pictures.ids[picture] && reader.result != nil }
        if reader.result?.fragmentMap == nil {
            try await waitUntil("reading of picture \(picture)") { pictures.document.waiting > 0 }
            pictures.document.answer(with: pictures.reading(picture), width: pictures.width(picture))
            try await waitUntil("words of picture \(picture)") { reader.result?.fragmentMap != nil }
        }
    }

    func select(_ letters: Range<Int>, adding: Bool = false) throws {
        guard let span = reader.result?.fragmentMap?.span(in: letters) else { throw CheckFailure("No words to select.") }
        reader.commitFragment(span, additive: adding)
    }

    func finish() async {
        model.closed()
        await pictures.finish()
    }
}

@MainActor
enum ClipboardModelChecks {
    private static let pdf = CopiedFile(name: "Studio lease.pdf", path: "/Harbour/Studio lease.pdf", type: "com.adobe.pdf")

    static func run(directory: URL) async throws {
        let parts: [(String, (URL) async throws -> Void)] = [
            ("opening", checkOpening), ("arrivals", checkArrivals), ("pointing", checkPointing), ("holding", checkHolding),
            ("cells", checkCells), ("escape", checkEscape), ("arrows", checkArrows), ("space", checkSpaceAtFirst), ("return", checkReturn),
            ("picture-keys", checkKeysInPicture), ("closing-by-key", checkClosingByKey),
            ("numbers", checkNumbers), ("order", checkOrder), ("pins", checkPins), ("deleting", checkDeleting),
            ("later-dates", checkLaterDates),
            ("captions", checkDeletedCaption), ("copying", checkCopying), ("editing", checkEditing), ("dragging", checkDragging), ("search", checkSearch),
            ("late-results", checkLateResults), ("pausing", checkPausing), ("old", checkOldItems), ("old-on-disk", checkOldOnDisk),
            ("clock", checkClockAhead), ("full-list", checkEditingFullList), ("pictures", checkPictures), ("picture-text", checkPictureText), ("failures", checkFailures), ("speed", checkSpeed)
        ]
        for (name, part) in parts { try await part(directory.appending(path: name)) }
    }

    // MARK: Opening

    private static func checkOpening(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, newest = stage.pictures.ids[1]
        try await stage.open()
        try check(model.shown == newest && model.pane == .reader && !model.isHeld && model.keepsReaderWidth,
                  "With the setting on and a picture as the newest copy, the window opens with it in the reader")
        try await waitUntil("picture in the reader") { stage.reader.activeHistoryID == newest }
        model.closed()
        try check(!model.isOpen && model.pane == .closed && model.shown == nil && !model.keepsReaderWidth,
                  "Closing the window closes the pane")

        let text = stage.clips.copied("Harbour Ferries", at: 2_000)
        try await stage.open()
        try check(model.pane == .closed && model.rows.map(\.id) == [text, newest, stage.pictures.ids[0]],
                  "With a text as the newest copy, the window opens with the list alone, newest first")
        model.closed()

        stage.clips.remove([text])
        stage.preferences.startsWithNewestPicture = false
        try await stage.open()
        try check(model.pane == .closed, "With the setting off, the newest picture doesn't open by itself")
        await stage.finish()
    }

    private static func checkArrivals(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 1)
        let model = stage.model
        try stage.copyPicture(5)
        model.opened()
        try check(model.shown == stage.pictures.ids[0],
                  "While a picture copied just before opening is being saved, the previous one shows")
        try await waitUntil("new picture") { stage.reader.historyEntries.count == 2 }
        let arrived = model.rows[0].id
        try check(arrived != stage.pictures.ids[0] && model.shown == arrived && model.pane == .reader,
                  "A picture copied just before opening shows as soon as it is in history")

        try stage.copyPicture(6)
        try await waitUntil("copy while open") { stage.reader.historyEntries.count == 3 }
        try check(model.shown == arrived && model.rows[0].id != arrived,
                  "A picture copied while the window is open joins the list on top, and the pane stays")
        model.closed()

        for (number, act, what) in [
            (7, { _ = model.press(.down) }, "chosen a row"),
            (8, { model.query = "harbour" }, "typed"),
            (9, { model.closePane() }, "closed the pane")
        ] as [(Int, () -> Void, String)] {
            try stage.copyPicture(number)
            model.opened()
            act()
            let before = model.shown
            let count = stage.reader.historyEntries.count
            try await waitUntil("picture \(number)") { stage.reader.historyEntries.count == count + 1 }
            try check(model.shown == before && model.shown != model.recentItems[0].id,
                      "A late picture doesn't open once the user has \(what)")
            model.closed()
        }

        stage.clips.copied("Harbour Ferries", at: Date().timeIntervalSinceReferenceDate)
        try await stage.open()
        model.delete(model.rows[0].id)
        await stage.reader.removeImages([stage.pictures.ids[0]])
        try check(!model.rows.contains { $0.id == stage.pictures.ids[0] } && model.pane == .closed,
                  "Nor once the user has deleted the text above it")
        await stage.finish()
    }

    // MARK: Pointing

    private static func checkPointing(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let a = stage.clips.copied("Harbour Ferries", at: 3), b = stage.clips.copied("Old Quay", at: 2)
        let c = stage.clips.copied("Skerry Island", at: 1)
        try await stage.open()
        model.point(at: a)
        try await stage.pass(5)
        try check(model.pane == .closed, "Nothing opens by itself while the pointer rests where the window appeared")
        model.pointerDidMove()
        try await stage.pass(0.69)
        try check(model.pane == .closed, "A row under the pointer waits")
        try await stage.pass(0.01)
        try check(model.shown == a && model.pane == .text && !model.isHeld && !model.keepsReaderWidth,
                  "Resting on a row for 0.7 seconds opens the pane on it")

        stage.point(at: b)
        try await stage.pass(0.17)
        try check(model.shown == a, "Another row waits a moment too")
        try await stage.pass(0.01)
        try check(model.shown == b, "Pointing at another row for 0.18 seconds changes the pane")

        stage.point(at: a)
        try await stage.pass(0.1)
        stage.point(at: c)
        try await stage.pass(0.1)
        try check(model.shown == b, "Each row starts its own wait")
        stage.point(at: c)
        try await stage.pass(0.08)
        try check(model.shown == c, "Moving on within a row doesn't start its wait again")

        stage.point(at: b)
        model.stopPointing()
        try await stage.pass(1)
        model.stopPointing()
        try await stage.pass(1)
        try check(model.shown == c, "Rows crossed on the way to the pane change nothing")
        stage.point(at: a)
        try await stage.pass(0.18)
        try check(model.shown == a, "Turning back to a row crossed on the way shows it")

        stage.point(at: b)
        model.stopPointing()
        try await stage.pass(1)
        try check(model.shown == a, "Leaving a row, or reaching one of its buttons, ends the wait")
        stage.point(at: b)
        model.listScrolled()
        model.point(at: c)
        try await stage.pass(1)
        try check(model.shown == a, "While the list scrolls under the pointer, the pane stays")
        model.pointerDidMove()
        try await stage.pass(0.18)
        try check(model.shown == c, "After scrolling, the pane follows again once the pointer moves")

        model.escape()
        stage.point(at: c)
        try await stage.pass(1)
        try check(model.pane == .closed, "A pane closed with Esc stays closed while the pointer stays on that row")
        stage.point(at: b)
        try await stage.pass(0.18)
        try check(model.pane == .closed, "A closed pane needs the longer wait again")
        try await stage.pass(0.52)
        try check(model.shown == b, "Another row opens the pane again")

        stage.point(at: a)
        model.closed()
        try await stage.pass(1)
        try await stage.open()
        try await stage.pass(1)
        try check(model.pane == .closed, "A wait doesn't outlive the window")

        stage.point(at: a)
        stage.clips.copied("Paper birds", at: 9)
        try await stage.pass(1)
        try check(model.pane == .closed, "A new copy moves the rows, so the wait for the one under the pointer ends")
        stage.preferences.opensPaneOnHover = false
        stage.point(at: b)
        try await stage.pass(1)
        try check(model.pane == .closed, "With the setting off, pointing never opens the pane")
        await stage.finish()
    }

    // MARK: Holding the pane

    private static func checkHolding(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, picture = stage.pictures.ids[0], other = stage.pictures.ids[1]
        let text = stage.clips.copied("Harbour Ferries", at: 5_000)
        try await stage.open()
        model.click(picture)
        try check(model.shown == picture && model.isHeld && stage.closings == 0, "A click on a picture opens it at once")
        stage.point(at: other)
        try await stage.pass(5)
        try check(model.shown == picture, "A clicked picture stays while the pointer crosses other rows")
        model.show(text)
        try check(model.pane == .text && model.keepsReaderWidth && !model.isHeld,
                  "From a picture to a text, the window keeps its width")
        model.closePane()
        model.show(text)
        try check(!model.keepsReaderWidth, "Once the pane has closed, a text gets the narrow one")

        model.show(picture)
        try await stage.read(0)
        try check(!model.hasUncopiedWork, "A picture without a selection doesn't hold the pane")
        try stage.select(0..<5)
        model.stopPointing()
        stage.point(at: other)
        try await stage.pass(5)
        try check(model.shown == picture && model.hasUncopiedWork, "Selected words keep the pane on their picture")
        stage.reader.clearAllFragments()
        try check(!model.hasUncopiedWork, "Cleared words no longer keep it")
        stage.reader.undoClearFragments()
        try check(model.hasUncopiedWork, "Words that Undo brings back keep it again")
        model.click(picture)
        model.copySelection()
        try check(stage.boardText == "ALPHA" && stage.reader.notice == "Copied selection." && !model.isHeld && !model.hasUncopiedWork,
                  "Copying the words lets go of the pane, also after a click, and the window stays open")
        stage.point(at: text)
        try await stage.pass(0.18)
        try check(model.shown == text && model.copied == nil,
                  "After copying, the pane follows the pointer again, and the button's tick goes with its picture")

        model.show(picture)
        try await waitUntil("saved words") { stage.reader.activeHistoryID == picture && stage.reader.canCopySelection }
        try check(!model.hasUncopiedWork, "Words saved on an earlier visit don't hold the pane")
        model.stopPointing()
        stage.point(at: text)
        try await stage.pass(0.18)
        try check(model.shown == text, "So the pane follows the pointer away from them")
        model.show(picture)
        try await waitUntil("saved words again") { stage.reader.activeHistoryID == picture && stage.reader.canCopySelection }
        try stage.select(6..<10, adding: true)
        try check(model.hasUncopiedWork, "Adding to them does hold it")
        stage.board.clearContents()
        model.copyAllText()
        try check(stage.boardText == "ALPHA BETA" && stage.reader.notice == "Copied all text." && !model.hasUncopiedWork,
                  "Copy All Text lets go of the pane too")
        try await stage.pass(1.3)
        try check(model.isOpen, "The window stays after a button copied")

        model.click(other)
        stage.board.clearContents()
        model.copySelection()
        try check(model.copied == nil && model.isHeld && stage.boardText == nil,
                  "With nothing to copy yet, Copy Selection claims nothing")
        await stage.finish()

        let failing = try await Stage(root.appending(path: "failing"), pictures: 1, liveText: .failing)
        let document = failing.pictures.document
        try await failing.open()
        try await waitUntil("first reading") { document.waiting == 1 }
        document.answer(failure: true)
        try await waitUntil("failed reading") { failing.reader.result?.readFailed == true }
        failing.model.click(failing.pictures.ids[0])
        try await waitUntil("second reading") { document.waiting == 1 }
        try check(document.calls == 2, "A click on a picture that couldn't be read tries it again")
        await failing.finish()
    }

    private static func checkCells(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 1)
        let model = stage.model
        let columns = [CGRect(x: 10, y: 10, width: 50, height: 60), CGRect(x: 60, y: 10, width: 50, height: 60)]
        let rows = (0..<3).map { CGRect(x: 10, y: 10 + CGFloat($0) * 20, width: 100, height: 20) }
        var reading = stage.pictures.reading(0)
        reading.tables = [DocumentTable(id: "trips", rows: [["Departs", "Arrives"], ["07:10", "07:45"], ["09:30", "10:05"]],
                                        bounds: CGRect(x: 10, y: 10, width: 100, height: 60), rowBounds: rows,
                                        columnBounds: columns)]
        try await stage.open()
        try await waitUntil("reading") { stage.pictures.document.waiting > 0 }
        stage.pictures.document.answer(with: reading)
        try await waitUntil("table") { !stage.reader.tables.isEmpty }
        stage.reader.toggleCellSelection()
        try check(!model.hasUncopiedWork, "Cells waiting to be selected don't hold the pane")
        stage.reader.commitCells(tableID: "trips", rows: 1...1, columns: 0...1, additive: false)
        stage.reader.commitCells(tableID: "trips", rows: 2...2, columns: 0...1, additive: true)
        try check(model.hasUncopiedWork, "Selected cells hold the pane")
        model.escape()
        try check(stage.reader.isSelectingCells && !stage.reader.canCopyTable && model.pane == .reader,
                  "Esc clears every selected cell first")
        model.escape()
        try check(model.pane == .closed && model.isOpen, "The next Esc closes the pane")
        model.show(stage.pictures.ids[0])
        stage.reader.commitCells(tableID: "trips", rows: 1...1, columns: 0...1, additive: false)
        try check(model.press(.enter) && stage.boardText == "07:10\t07:45", "Return copies the selected cells")
        try await stage.pass(0.38)
        try check(stage.closings == 1, "Then the window closes")
        await stage.finish()
    }

    // MARK: Keyboard

    private static func checkEscape(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 1)
        let model = stage.model, picture = stage.pictures.ids[0]
        stage.clips.copied("Harbour Ferries", at: 5_000)
        try await stage.open()
        try await stage.search("alpha")
        model.click(picture)
        try await stage.read(0)
        try stage.select(0..<5)
        try check(model.press(.escape) && !stage.reader.hasSelection && model.shown == picture, "Esc first clears the selection")
        _ = model.press(.escape)
        try check(model.pane == .closed && model.query == "alpha", "Then it closes the pane")
        _ = model.press(.escape)
        try check(model.query.isEmpty && !model.isSearching && stage.closings == 0, "Then it clears the search")
        _ = model.press(.escape)
        try check(stage.closings == 1 && !model.isOpen, "Then it closes the window")

        try await stage.open()
        model.click(picture)
        try stage.select(0..<5)
        model.closed()
        try await stage.open()
        model.click(picture)
        try await waitUntil("saved words") { stage.reader.canCopySelection }
        _ = model.press(.escape)
        try check(model.pane == .closed && stage.reader.hasSelection,
                  "Words saved on an earlier visit stay, and Esc closes the pane at once")
        await stage.finish()
    }

    private static func checkSpaceAtFirst(_ root: URL) async throws {
        let empty = try await Stage(root.appending(path: "empty"))
        try await empty.open()
        try check(!empty.model.press(.space) && empty.model.pane == .closed, "With nothing in the list, Space is the search field's")
        await empty.finish()

        let stage = try await Stage(root.appending(path: "filled"), pictures: 1)
        let model = stage.model, picture = stage.pictures.ids[0]
        stage.preferences.startsWithNewestPicture = false
        let older = stage.clips.copied("Harbour Ferries", at: 500)
        try await stage.open()
        try check(model.pane == .closed && model.chosen == nil && model.rows.first?.id == picture,
                  "With the setting off, the window opens with the list alone, also with a picture on top")
        try check(model.press(.space) && model.chosen == picture && model.shown == picture && model.pane == .reader && model.isHeld,
                  "Space right away opens the top row's picture, and chooses its row")
        try await waitUntil("picture in the reader") { stage.reader.activeHistoryID == picture }
        try check(model.press(.space) && model.pane == .closed && model.chosen == picture, "Space again closes it, and the row stays chosen")
        _ = model.press(.down)
        try check(model.chosen == older && model.pane == .closed, "The arrow keys go on from there")
        model.closed()

        try await stage.open()
        stage.point(at: older)
        try await stage.pass(0.7)
        try check(model.shown == older && model.chosen == nil, "Pointing shows a row without choosing it")
        try check(model.press(.space) && model.pane == .closed && model.chosen == older,
                  "Space then closes the row in the pane, rather than opening another one")
        model.closed()

        try await stage.open()
        model.query = "harbour"
        try await stage.settle()
        try check(!model.press(.space) && model.pane == .closed, "During a search Space is a space in the query")
        await stage.finish()
    }

    private static func checkArrows(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ids = (0..<5).map { stage.clips.copied("Trip \($0)", at: Double(10 - $0)) }
        stage.clips.setPin(0, for: ids[4])
        let rows = [ids[4]] + ids[0..<4]
        try await stage.open()
        let needRows: [ClipboardModel.Key] = [.enter, .tab, .pin, .delete, .copy]
        try check(!needRows.contains(where: model.press) && model.pane == .closed,
                  "With nothing chosen, keys that need a row do what they normally do")
        _ = model.press(.down)
        try check(model.chosen == rows[0] && model.isChoosing && model.pane == .closed,
                  "Down starts at the first row, and the pane stays closed")
        _ = model.press(.down)
        _ = model.press(.up)
        _ = model.press(.up)
        try check(model.chosen == rows[0], "Up stops at the first row")
        for _ in 0..<9 { _ = model.press(.down) }
        try check(model.chosen == rows[4], "Down stops at the last row")

        try check(model.press(.space) && model.shown == rows[4] && model.isHeld, "Space shows the chosen row")
        _ = model.press(.up)
        try check(model.shown == rows[3] && model.chosen == rows[3], "The open pane follows the arrow keys")
        try check(model.press(.space) && model.pane == .closed && model.chosen == rows[3],
                  "Space again closes the pane, and the row stays chosen")

        stage.point(at: rows[1])
        _ = model.press(.up)
        try await stage.pass(1)
        try check(model.pane == .closed && model.chosen == rows[2], "An arrow key ends the pointer's wait")
        stage.point(at: rows[4])
        try await stage.pass(0.7)
        try check(model.shown == rows[4] && model.chosen == rows[2], "Pointing shows another row without choosing it")
        _ = model.press(.down)
        try check(model.chosen == rows[3] && model.shown == rows[3], "The arrow keys go on from the chosen row")

        stage.clips.remove([rows[3]])
        try await stage.settle()
        try check(model.chosen == nil && model.pane == .closed, "A chosen row that leaves the list is no longer chosen or shown")
        try check(!model.press(.enter) && stage.closings == 0, "Return then copies nothing")
        model.show(rows[1])
        _ = model.press(.down)
        try check(model.chosen == rows[2] && model.shown == rows[2], "With only the pane open, the arrow keys go on from its row")

        model.readerHasKeyboard = true
        try check(!model.press(.down) && !model.press(.space) && model.chosen == rows[2],
                  "With the keyboard in the picture, arrows and Space are the picture's")
        model.closed()
        stage.clips.remove(Set(ids))
        try await stage.open()
        try check(model.isEmpty && model.press(.down) && model.chosen == nil, "Arrow keys do nothing in an empty list")
        await stage.finish()
    }

    private static func checkReturn(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, picture = stage.pictures.ids[0]
        let ferry = stage.clips.copied("Harbour Ferries", at: 5_000), quay = stage.clips.copied("Old Quay harbour", at: 4_000)
        try await stage.open()
        _ = model.press(.down)
        _ = model.press(.down)
        try check(model.press(.enter), "Return works on the chosen row")
        try await stage.settle()
        try check(stage.boardText == "Old Quay harbour" && model.copied == .row(quay) && stage.closings == 0,
                  "Return copies the chosen row, which says Copied")
        try await stage.pass(0.05)
        try check(stage.closings == 1 && !model.isOpen && model.copied == nil, "Then the window closes before ⌘V could reach it")

        try await stage.open()
        _ = model.press(.number(1))
        try await stage.settle()
        try await stage.pass(0.05)
        try check(stage.closings == 2 && !model.isOpen, "So it does after ⌘1")

        try await stage.open()
        model.click(quay)
        try await stage.settle()
        try await stage.pass(0.37)
        try check(stage.closings == 2 && model.copied == .row(quay), "After a click it leaves time to read that")
        try await stage.pass(0.01)
        try check(stage.closings == 3 && !model.isOpen && model.copied == nil, "Then it closes")

        try await stage.open()
        try await stage.search("harbour")
        try check(model.chosen == model.results.first?.id && model.results.map(\.id) == [quay, ferry],
                  "During a search the first result is the chosen one")
        _ = model.press(.down)
        try check(model.chosen == ferry, "Down goes on from the first result")
        _ = model.press(.up)
        stage.point(at: ferry)
        try await stage.pass(0.7)
        _ = model.press(.enter)
        try await stage.settle()
        try check(model.copied == .row(quay), "Return copies the chosen result, whatever the pointer shows")
        try await stage.pass(0.38)

        try await stage.open()
        model.query = "indexed"
        try await waitUntil("pictures found") { !model.isLookingUp && model.results.count == 2 }
        model.click(picture)
        try await stage.read(0)
        try check(model.chosen == nil && model.shown == picture, "A clicked picture takes over from the first result")
        try stage.select(0..<5)
        _ = model.press(.enter)
        try check(stage.boardText == "ALPHA" && stage.reader.notice == "Copied selection.",
                  "Return copies words selected in a result rather than the first result")
        try await stage.pass(0.38)
        try check(stage.closings == 5, "Then the window closes as well")

        try await stage.open()
        model.show(picture)
        try await waitUntil("saved words") { stage.reader.canCopySelection }
        stage.board.clearContents()
        try check(model.press(.tab) && model.readerHasKeyboard && model.press(.copy) && stage.boardText == "ALPHA",
                  "With the keyboard in the picture, ⌘C copies its saved words and the window stays open")
        try await stage.pass(1.3)
        try check(model.isOpen && stage.closings == 5, "It stays open after the tick too")
        _ = model.press(.tab)
        try check(!model.readerHasKeyboard, "Tab goes back to the list")
        model.closePane()
        _ = model.press(.down)
        _ = model.press(.copy)
        try await stage.settle()
        try check(stage.boardText == "Old Quay harbour" && model.copied == .row(quay), "⌘C copies the chosen row")
        try await stage.pass(1.3)
        try check(model.isOpen && stage.closings == 5, "⌘C never closes the window")

        model.show(picture)
        try stage.select(0..<5)
        try await stage.search("quay")
        _ = model.press(.enter)
        try await stage.settle()
        try check(model.copied == .row(quay), "After typing, Return copies the first result, not words selected before")
        await stage.finish()
    }

    /// Keys pressed in a picture that the pane shows because the pointer rested on its row, while another row is chosen.
    private static func checkKeysInPicture(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, older = stage.pictures.ids[0], newer = stage.pictures.ids[1]
        stage.preferences.startsWithNewestPicture = false
        // The pointer rests on the older picture's row, and Tab moves the keyboard into the picture.
        func enterOlder() async throws {
            stage.point(at: older)
            try await stage.pass(0.7)
            try await waitUntil("the older picture") { model.shown == older && stage.reader.activeHistoryID == older }
            guard !model.isHeld, model.press(.tab), model.readerHasKeyboard else { throw CheckFailure("The picture has no keyboard.") }
        }
        try await stage.open()
        model.query = "indexed"
        try await waitUntil("both pictures found") { !model.isLookingUp && model.results.count == 2 }
        try await enterOlder()
        try check(model.chosen == newer && model.subjectPicture?.id == older,
                  "With the keyboard in a result that pointing opened, ⌘S saves that picture, not the first result")
        try check(model.press(.delete) && model.deleted?.id == older, "⌥⌫ deletes that picture")
        model.undoDelete()
        try await enterOlder()
        _ = model.press(.pin)
        try await waitUntil("the pin") { !model.pinnedItems.isEmpty }
        try check(model.pinnedItems.map(\.id) == [older], "⌥P pins it")
        _ = model.press(.pin)
        try await waitUntil("no pin") { model.pinnedItems.isEmpty }
        model.closed()

        try await stage.open()
        _ = model.press(.down)
        try await enterOlder()
        try check(model.chosen == newer && model.press(.delete) && model.deleted?.id == older,
                  "Without a search, ⌥⌫ there deletes that picture, not the row chosen with the arrow keys")
        model.undoDelete()
        try await enterOlder()
        stage.board.clearContents()
        _ = model.press(.copy)
        try await waitUntil("the copy") { model.copied != nil }
        try check(model.copied == .shown && stage.board.data(forType: .png) != nil && model.isOpen,
                  "With nothing selected in it, ⌘C copies that picture and the window stays open")
        _ = model.press(.enter)
        try await waitUntil("the copy after Return") { model.copied != .shown }
        try check(model.copied == .row(older), "Return copies that picture too")
        try await stage.pass(0.05)
        try check(stage.closings == 1 && !model.isOpen, "Then the window closes")
        await stage.finish()
    }

    /// No other window follows Return and ⌘1 to ⌘9, and the next key, such as ⌘V, is meant for the app in front.
    private static func checkClosingByKey(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model, ferry = stage.clips.copied("Harbour Ferries", at: 2)
        stage.clips.copied("Old Quay", at: 1)
        // Opens the window, closes it, and tells whether the keyboard goes back to the app in front at once.
        func closed(_ how: () -> Void, waiting seconds: Double) async throws -> Bool {
            try await stage.open()
            let closings = stage.closings
            how()
            try await stage.settle()
            try await stage.pass(seconds)
            guard stage.closings == closings + 1, !model.isOpen else { throw CheckFailure("The window didn't close.") }
            return model.closedByKey
        }
        let afterReturn = try await closed({ _ = model.press(.down); _ = model.press(.enter) }, waiting: ClipboardModel.keyFeedback)
        let afterNumber = try await closed({ _ = model.press(.number(2)) }, waiting: ClipboardModel.keyFeedback)
        let afterEscape = try await closed({ _ = model.press(.escape) }, waiting: 0)
        let afterClick = try await closed({ model.click(ferry) }, waiting: ClipboardModel.rowFeedback)
        try check(afterReturn && afterNumber, "After Return and ⌘1 to ⌘9 the keyboard goes back to the app in front at once")
        try check(!afterEscape && !afterClick, "After other closings, such as Esc or a click on a row, it waits as before")
        await stage.finish()
    }

    private static func checkNumbers(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ids = (0..<12).map { stage.clips.copied("Trip \($0)", at: Double(100 - $0)) }
        stage.clips.setPin(0, for: ids[0])
        try await stage.open()
        try check(model.numberedRows == Array(ids[1...9]), "⌘1 to ⌘9 are the nine newest items that aren't pinned")
        try check(model.press(.number(9)) && !model.press(.number(10)), "There is no tenth")
        try await stage.settle()
        try check(stage.boardText == "Trip 9" && model.copied == .row(ids[9]), "⌘9 copies the ninth")
        try await stage.pass(0.38)
        try await stage.open()
        try await stage.search("trip 1")
        try check(model.numberedRows == [ids[1], ids[10], ids[11]] && !model.press(.number(4)) && model.press(.number(2)),
                  "During a search the numbers count the results")
        try await stage.settle()
        try check(stage.boardText == "Trip 10", "⌘2 copies the second result")
        await stage.finish()
    }

    // MARK: The list

    private static func checkOrder(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let a = stage.clips.copied("Harbour Ferries", at: 3), b = stage.clips.copied("Old Quay", at: 2)
        let c = stage.clips.copied("Skerry Island", at: 1)
        try await stage.open()
        try check(model.rows.map(\.id) == [a, b, c], "The list starts newest first")
        _ = model.press(.down)
        _ = model.press(.down)
        _ = model.press(.down)
        _ = model.press(.copy)
        try await stage.settle()
        try check(stage.boardText == "Skerry Island" && model.rows.map(\.id) == [a, b, c],
                  "A row copied while the window is open keeps its place")
        let d = stage.clips.copied("Paper birds", at: 50)
        try check(model.rows.map(\.id) == [d, a, b, c], "A new copy joins on top")
        let e = stage.clips.copied("Lock Lane", at: 60)
        try check(model.rows.map(\.id) == [e, d, a, b, c], "So does the next")
        stage.clips.copied("Paper birds", at: 70)
        try check(model.rows.map(\.id) == [e, d, a, b, c], "A row that arrived while the window is open keeps its place too")
        model.closed()
        try await stage.open()
        try check(model.rows.map(\.id) == [c, d, e, a, b], "At the next opening, what was copied last is on top")
        await stage.finish()
    }

    /// After the clock was set back, the saved texts or the saved pictures can carry later dates than the clock shows. The list
    /// mixes them by date, so a copy made now goes above both kinds.
    private static func checkLaterDates(_ root: URL) async throws {
        let ahead = Date.now + 86_400
        /// As the app connects them.
        func connect(_ stage: ReadingStage, _ clips: ClipHistory) -> ClipboardModel {
            let reader: PanelModel = stage.model
            reader.captureClip = ClipImport.capture(from:)
            reader.onClip = { [unowned reader] in clips.add($0, from: $1, at: reader.dateForNewClip, limit: 200) }
            reader.newestClipDate = { clips.clips.map(\.date).max() }
            clips.start()
            return ClipboardModel(reader: reader, clips: clips, preferences: Preferences(defaults: MemoryDefaults()), pasteboard: stage.board)
        }

        // Pictures from a day ahead, then a text copied in another app.
        let pictures = try await ReadingStage(root.appending(path: "pictures"), images: 0, autostart: false)
        for number in 0..<3 {
            let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: number)))
            _ = try await pictures.store.insert(pixels, at: ahead + Double(number))
        }
        pictures.start()
        let texts = ClipHistory(store: ClipStore(directory: root.appending(path: "texts")))
        let list = connect(pictures, texts)
        try await waitUntil("three pictures") { pictures.model.historySettingsReady && pictures.model.historyEntries.count == 3 }
        pictures.board.clearContents()
        pictures.board.setString("Copied once the clock was right", forType: .string)
        try await waitUntil("the text") { texts.clips.count == 1 }
        try check(list.recentItems.first?.id == texts.clips[0].id && list.numberedRows.first == texts.clips[0].id,
                  "A text copied now goes above pictures that carry later dates, so ⌘1 copies it")
        await pictures.finish()
        await texts.finish()

        // Texts from a day ahead, then a new picture copied in another app.
        func textsAhead(_ name: String) -> ClipHistory {
            let clips = ClipHistory(store: ClipStore(directory: root.appending(path: name)))
            for number in 1...3 { clips.add(.text("Copied while the clock was ahead \(number)"), at: ahead + Double(number), limit: 200) }
            return clips
        }
        let elsewhere = try await ReadingStage(root.appending(path: "elsewhere"), images: 0)
        let notes = textsAhead("notes"), other = connect(elsewhere, notes)
        try await waitUntil("the history") { elsewhere.model.historySettingsReady }
        elsewhere.board.clearContents()
        guard elsewhere.board.setData(try ReadingStage.picture(number: 7), forType: .png) else { throw CheckFailure("Could not copy a picture.") }
        try await waitUntil("the picture") { elsewhere.model.historyEntries.count == 1 }
        let new = elsewhere.model.historyEntries[0].id
        try check(other.recentItems.first?.id == new && other.numberedRows.first == new,
                  "A picture copied now goes above texts that carry later dates, so ⌘1 copies it")
        await elsewhere.finish()
        await notes.finish()

        // Texts like those beside a picture from 2001, which is copied from the list.
        let older = try await ReadingStage(root.appending(path: "older"), images: 1)
        let kept = textsAhead("kept"), third = connect(older, kept)
        try await waitUntil("the picture from 2001") { older.model.historySettingsReady && older.model.historyEntries.count == 1 }
        let copied = await older.model.copyPicture(older.ids[0])
        try check(copied && third.recentItems.first?.id == older.ids[0] && third.numberedRows.first == older.ids[0],
                  "So does a picture copied from the list")
        await older.finish()
        await kept.finish()
    }

    private static func checkPins(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ids = (0..<6).map { stage.clips.copied("Trip \($0)", at: Double(100 - $0)) }
        try await stage.open()
        stage.point(at: ids[5])
        try check(model.press(.pin) && model.pinnedItems.map(\.id) == [ids[5]], "⌥P pins the row under the pointer")
        for id in ids[1...3].reversed() { model.togglePin(id) }
        try check(model.pinnedItems.map(\.id) == [ids[1], ids[2], ids[3], ids[5]], "A new pin goes on top")
        try check(model.rows.map(\.id) == [ids[1], ids[2], ids[3], ids[0], ids[4]], "Three pins are on view above the rest")

        model.movePin(ids[1], above: nil)
        try check(model.visiblePins.map(\.id) == [ids[2], ids[3], ids[1]],
                  "Moved below the last pin on view, a pin stays on view")
        model.showsAllPins = true
        try check(model.visiblePins.map(\.id) == [ids[2], ids[3], ids[1], ids[5]] && model.rows.count == 6,
                  "Showing all pins shows the fourth")
        let order = model.pinnedItems.map(\.id)
        for id in order {
            for position in 0...order.count {
                let before = model.pinnedItems.map(\.id)
                let above = before.indices.contains(position) ? before[position] : nil
                var expected = before
                if above != id {
                    expected.removeAll { $0 == id }
                    expected.insert(id, at: above.flatMap(expected.firstIndex) ?? expected.count)
                }
                model.movePin(id, above: above)
                guard model.pinnedItems.map(\.id) == expected else {
                    throw CheckFailure("A pin moved to position \(position) landed elsewhere.")
                }
            }
        }
        try check(true, "Every pin can move to every position, and dropping it on itself changes nothing")
        for turn in 0..<200 {
            let pins = model.pinnedItems.map(\.id)
            model.movePin(pins[2], above: pins[1])
            guard model.pinnedItems.map(\.id) == [pins[0], pins[2], pins[1], pins[3]] else {
                throw CheckFailure("Move \(turn) lost the order.")
            }
        }
        try check(Set(model.pinnedItems.compactMap(\.pin)).count == 4,
                  "200 moves between the same two pins never run out of places")

        model.togglePin(ids[1])
        try check(model.recentItems.map(\.id) == [ids[0], ids[1], ids[4]] && !model.pinnedItems.contains { $0.id == ids[1] },
                  "An unpinned row goes back to its place by date")
        model.movePin(ids[1], above: ids[2])
        try check(model.item(ids[1])?.pin == nil, "Only pinned rows can be moved")
        model.closed()
        try check(!model.showsAllPins, "The next opening shows three pins again")
        await stage.finish()
    }

    // MARK: Deleting

    private static func checkDeleting(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ids = (0..<8).map { stage.clips.copied("Trip \($0)", at: Double(100 - $0)) }
        func isStored(_ id: UUID) -> Bool { stage.clips.clips.contains { $0.id == id } }
        try await stage.open()
        model.delete(ids[0])
        try check(!model.rows.contains { $0.id == ids[0] } && isStored(ids[0]) && model.deleted?.id == ids[0],
                  "A deleted row goes at once, and is kept for Undo")
        model.undoDelete()
        try await stage.pass(9)
        try check(model.rows.first?.id == ids[0] && isStored(ids[0]) && model.deleted == nil,
                  "Undo puts it back in its place, for good")

        model.delete(ids[0])
        try await stage.pass(7.9)
        try check(isStored(ids[0]), "Undo is offered for 8 seconds")
        try await stage.pass(0.1)
        try check(!isStored(ids[0]) && model.deleted == nil, "Then the item is removed")
        model.delete(ids[1])
        try await stage.pass(4)
        model.delete(ids[2])
        try check(!isStored(ids[1]) && isStored(ids[2]) && model.deleted?.id == ids[2],
                  "A second delete removes the first item and offers Undo for the second")
        try await stage.pass(4)
        try check(model.deleted?.id == ids[2], "The second one has its own 8 seconds")
        model.closed()
        try check(!isStored(ids[2]) && model.deleted == nil, "Closing the window removes the deleted item")

        try await stage.open()
        model.show(ids[3], hold: true)
        model.delete(ids[3])
        try check(model.pane == .closed && model.shown == nil, "Deleting the shown item closes the pane")
        model.undoDelete()
        _ = model.press(.down)
        _ = model.press(.down)
        _ = model.press(.space)
        try check(model.press(.delete) && model.deleted?.id == ids[4] && model.chosen == ids[5] && model.shown == ids[5],
                  "⌥⌫ on the chosen row chooses the next one, and the open pane goes there")
        _ = model.press(.down)
        _ = model.press(.down)
        _ = model.press(.delete)
        try check(model.chosen == ids[6], "At the end of the list it chooses the one before")

        model.closed()
        try await stage.open()
        model.point(at: ids[3])
        try check(!model.press(.delete), "⌥⌫ leaves a row alone that the window opened under the pointer")
        model.pointerDidMove()
        try check(model.press(.delete) && model.deleted?.id == ids[3], "Once the pointer has moved, ⌥⌫ deletes the row under it")
        model.point(at: ids[5])
        try check(!model.press(.delete) && isStored(ids[5]), "A second ⌥⌫ leaves the row alone that moved up under the pointer")
        model.undoDelete()
        stage.point(at: ids[3])
        try await stage.search("trip")
        _ = model.press(.down)
        try check(model.press(.delete) && model.deleted != nil && !model.results.contains { $0.id == model.deleted?.id },
                  "After an arrow key it deletes the chosen result, which leaves the results")
        model.undoDelete()
        model.query = ""

        model.delete(ids[3])
        stage.clips.copied("Trip 3", at: 5_000)
        try check(model.item(ids[3]) != nil, "A deleted text that is copied again before Undo ends is back in the list")
        try await stage.pass(8)
        try check(isStored(ids[3]) && model.item(ids[3]) != nil && model.deleted == nil, "It stays once Undo has ended")
        await stage.finish()
    }

    /// The next launch looks again at a copy that also holds a picture.
    private static func checkDeletedCaption(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model, clips = stage.clips
        stage.reader.captureClip = ClipImport.capture(from:)
        stage.reader.onClip = { clip, _ in if case .text(let text, _, _) = clip { clips.copied(text, at: 1) } }
        try await stage.open()
        let item = NSPasteboardItem()
        item.setString("Old Quay at 08:15", forType: .string)
        item.setData(try ReadingStage.picture(number: 1), forType: .png)
        stage.board.clearContents()
        stage.board.writeObjects([item])
        try await waitUntil("a text and a picture") { model.recentItems.count == 2 }
        model.delete(clips.clips[0].id)
        model.closed()
        try await ReadingChecks.settle(0.3)

        var arrived = 0
        let restarted = PinChecks.makeModel(root, stage.board)
        restarted.captureClip = ClipImport.capture(from:)
        restarted.onClip = { _, _ in arrived += 1 }
        restarted.startHistory()
        try await waitUntil("restart") { restarted.historySettingsReady }
        try await ReadingChecks.settle(0.5)
        try check(clips.clips.isEmpty && arrived == 0 && restarted.historyEntries.count == 1,
                  "A deleted text that came with a picture doesn't come back at the next launch")
        await restarted.finishHistory()
        await stage.finish()
    }

    // MARK: Copying

    private static func checkCopying(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let text = stage.clips.copied("Harbour Ferries", at: 30)
        let link = stage.clips.copied("https://inkpluck.app", at: 20, kind: .link)
        let file = stage.clips.copied("Studio lease.pdf", at: 10, kind: .files, file: pdf)
        try await stage.open()
        model.click(text)
        try await stage.settle()
        try check(stage.boardText == "Harbour Ferries" && model.copied == .row(text) && model.pane == .closed,
                  "A click on a text copies it")
        try await stage.pass(0.38)
        try check(stage.closings == 1, "Then the window closes")
        try await stage.open()
        model.copyAndClose(text, plain: true)
        try await stage.settle()
        try check(stage.boardText == "plain Harbour Ferries", "Copy as Plain Text asks for plain text")
        model.closed()

        stage.clips.gone = [file]
        try await stage.open()
        stage.board.clearContents()
        model.click(file)
        try await stage.settle()
        try check(model.missing == [file] && model.copied == nil && stage.boardText == nil,
                  "A file that is gone says so instead of Copied")
        try await stage.pass(1)
        try check(model.isOpen, "The window stays open then")
        model.openFile(file)
        model.showInFinder(file)
        try await stage.settle()
        try check(stage.opened.isEmpty && stage.revealed.isEmpty && model.isOpen, "A file that is gone opens nothing")
        stage.clips.gone = []
        model.show(file)
        try check(model.pane == .reader && model.pages.clip == file && model.keepsReaderWidth, "A PDF opens in the reader")
        model.copyShown()
        try await stage.settle()
        try check(model.missing.isEmpty && model.copied == .shown && model.isOpen,
                  "Once the file is back it can be copied, and Copy File leaves the window open")
        model.show(text)
        try check(model.pages.clip == nil && model.copied == nil && model.pane == .text, "Leaving the PDF closes it")
        model.copyShown()
        try await stage.settle()
        try check(model.copied == .row(text), "A text copied from the pane ticks its row")
        model.showInFinder(file)
        try await stage.settle()
        try check(stage.revealed.map(\.lastPathComponent) == ["Studio lease.pdf"] && !model.isOpen,
                  "Show in Finder closes the window")

        try await stage.open()
        model.openInBrowser(text)
        try check(stage.opened.isEmpty && model.isOpen, "Only links open in the browser")
        model.copyText("/Harbour/Studio lease.pdf", from: file)
        try check(stage.boardText == "/Harbour/Studio lease.pdf" && model.copied == .row(file),
                  "Copy Path copies the path and ticks the row")
        model.copyText("", from: file)
        try check(stage.boardText == "/Harbour/Studio lease.pdf", "An empty text never replaces what is on the clipboard")
        try await stage.pass(0.38)
        try check(!model.isOpen, "Then the window closes as well")

        let closings = stage.closings
        stage.clips.holdsCopies = true
        try await stage.open()
        model.click(link)
        try await waitUntil("copy under way") { !stage.clips.copies.isEmpty }
        model.closed()
        try await stage.open()
        stage.clips.finishCopy()
        try await stage.settle()
        try check(model.copied == nil, "A copy that finishes after the window closed ticks nothing at the next opening")
        try await stage.pass(1)
        try check(model.isOpen && stage.closings == closings, "It doesn't close the window that is open by then")
        model.openFile(file)
        try await waitUntil("file being found") { !stage.clips.copies.isEmpty }
        model.closed()
        try await stage.open()
        stage.clips.finishCopy()
        try await stage.settle()
        try check(stage.opened.isEmpty && model.isOpen, "Nor does a file open that was found after the window closed")

        // ClipHistory gives up on a file that a slow disk brings after something newer was copied.
        stage.clips.gone = [file]
        model.click(file)
        try await waitUntil("file being looked for") { !stage.clips.copies.isEmpty }
        stage.board.clearContents()
        stage.board.setString("Old Quay", forType: .string)
        stage.clips.finishCopy()
        try await stage.settle()
        try check(model.copied == nil && model.missing.isEmpty && model.isOpen,
                  "A file that wasn't copied because something newer was is neither Copied nor missing")
        await stage.finish()
    }

    // MARK: Editing and dragging

    private static func checkEditing(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let text = stage.clips.copied("Harbour Ferries", at: 30), other = stage.clips.copied("Old Quay", at: 20)
        let file = stage.clips.copied("Studio lease.pdf", at: 10, kind: .files, file: pdf)
        try await stage.open()
        model.edit(file)
        try check(model.editing == nil && model.pane == .closed, "Files have no text to edit")
        model.edit(text)
        try check(model.editing == text && model.shown == text && model.isHeld, "Edit opens the text in the pane and holds it")
        for key in [.up, .down, .enter, .space, .tab, .number(1), .pin, .delete, .copy] as [ClipboardModel.Key] {
            guard !model.press(key) else { throw CheckFailure("\(key) reached the list while a text was being edited.") }
        }
        try check(model.item(text)?.pin == nil && model.deleted == nil && model.chosen == nil,
                  "While a text is being edited, its keys go to the editor")
        stage.point(at: other)
        try await stage.pass(5)
        try check(model.shown == text, "The pane stays while a text is being edited")
        _ = model.press(.escape)
        try check(model.editing == nil && model.shown == text, "Esc leaves the editor and keeps the pane")
        model.edit(text)
        model.saveEdit("")
        try check(model.editing == nil && stage.clips.text(of: text) == "Harbour Ferries", "An emptied text isn't saved")
        model.edit(text)
        model.saveEdit("Skerry Island")
        try check(model.editing == nil && stage.clips.text(of: text) == "Skerry Island", "Save keeps the new text")
        model.edit(text)
        model.show(other)
        try check(model.editing == nil, "Another item in the pane ends the editing")

        try await stage.search("ferries")
        try check(model.results.isEmpty, "A search looks through the text as edited")
        model.edit(other)
        model.saveEdit("Harbour Ferries, Old Quay")
        try await waitUntil("edited text found") { model.results.map(\.id) == [other] }
        try check(true, "Results follow an edit made during the search")
        await stage.finish()
    }

    /// Something is copied while the oldest text of a full list is being edited, as with Cut or Copy in the editor.
    private static func checkEditingFullList(_ root: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let clips = ClipHistory(store: ClipStore(directory: root.appending(path: "clips")))
        let model = ClipboardModel(reader: PanelModel(pasteboard: board), clips: clips, preferences: Preferences(defaults: MemoryDefaults()),
                                   pasteboard: board)
        clips.start()
        for number in 1...3 { clips.add(.text("Crossing \(number)"), at: .now - 60 + Double(number), limit: 3) }
        guard let oldest = clips.clips.last else { throw CheckFailure("No oldest text.") }
        model.opened()
        model.edit(oldest.id)
        model.editedText = { "Crossing 1, then the late ferry" }
        // The app saves a copy made in its window as one from Inkpluck, under the limit from Settings.
        clips.add(.text("the late ferry"), from: .inkpluck, at: .now, limit: 3)
        try await ReadingChecks.settle(0.1)
        try check(clips.clips.map(\.title) == ["the late ferry", "Crossing 3", "Crossing 1"] && model.editing == oldest.id && model.shown == oldest.id,
                  "A copy made while the oldest text of a full list is edited takes the next oldest, and the editing goes on")
        model.finishEditing()
        try check(clips.text(of: oldest.id) == "Crossing 1, then the late ferry" && clips.clips.last?.id == oldest.id &&
                  clips.clips.last?.date == oldest.date, "The edit is saved, and the text keeps its date, as every edited text does")

        // With a limit of 1 the edited text and the copy just made can't both count, and both stay.
        clips.trim(to: 1)
        guard let only = clips.clips.first, clips.clips.count == 1 else { throw CheckFailure("No single text.") }
        model.edit(only.id)
        clips.add(.text("Skerry"), from: .inkpluck, at: .now, limit: 1)
        try await ReadingChecks.settle(0.1)
        try check(clips.clips.map(\.title) == ["Skerry", only.title] && model.editing == only.id,
                  "With a limit of 1 too, the text being edited stays beside the copy")
        model.cancelEditing()
        model.closed()
        await clips.finish()
    }

    private static func checkDragging(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let a = stage.clips.copied("Harbour Ferries", at: 30), b = stage.clips.copied("Old Quay", at: 20)
        try await stage.open()
        model.show(a, hold: true)
        model.dragStarted()
        try check(model.isDragging && model.pane == .closed, "Dragging a row closes the pane at once")
        stage.point(at: b)
        try await stage.pass(5)
        try check(model.pane == .closed, "Nothing opens during a drag")
        model.dragEnded(dropped: false)
        try check(!model.isDragging && model.isOpen, "The window stays when the drop is refused")
        model.dragStarted()
        model.dragEnded(dropped: true)
        try check(!model.isOpen && stage.closings == 1, "It closes after a drop")
        try await stage.open()
        model.dragStarted()
        model.closed()
        try await stage.open()
        try check(!model.isDragging, "A drag doesn't outlive the window")
        model.dragEnded(dropped: true)
        try check(model.isOpen, "Its end doesn't close the next one")
        await stage.finish()
    }

    // MARK: Searching

    private static func checkSearch(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, pictures = stage.pictures.ids
        let text = stage.clips.copied("Indexed harbour", at: 5_000), pinned = stage.clips.copied("Indexed ferries", at: 1)
        stage.clips.copied("Old Quay", at: 6_000)
        stage.clips.setPin(0, for: pinned)
        try await stage.open()
        try await stage.search("  INDEXED ")
        try await waitUntil("pictures") { model.results.count == 4 }
        try check(model.rows.map(\.id) == [pinned, text, pictures[1], pictures[0]],
                  "Results are the pinned ones, then the newest first")
        model.filter = .images
        try check(model.results.map(\.id) == [pictures[1], pictures[0]] && model.chosen == pictures[1],
                  "Images leaves the pictures")
        model.filter = .text
        try check(model.results.map(\.id) == [pinned, text], "Text leaves everything else")
        _ = model.press(.down)
        model.filter = .all
        try check(model.chosen == pinned, "Changing the filter starts again at the first result")

        let late = stage.clips.copied("Indexed later", at: 7_000)
        try await waitUntil("new copy found") { model.results.contains { $0.id == late } }
        try check(model.results.map(\.id) == [pinned, late, text, pictures[1], pictures[0]], "A new copy joins the open search")
        model.delete(late)
        try check(!model.results.contains { $0.id == late }, "A deleted item leaves it at once")
        model.undoDelete()
        try check(model.results.contains { $0.id == late }, "Undo brings it back")
        model.query = ""
        try check(!model.isSearching && model.filter == .all && model.results.isEmpty && model.rows.count == 6,
                  "Clearing the search brings back the list")
        model.query = "   "
        try check(!model.isSearching && model.rows.count == 6, "Spaces alone search for nothing")
        model.query = ""

        model.show(pictures[0], hold: true)
        try await stage.search("ferries")
        try check(model.shown == pinned && !model.isHeld && model.keepsReaderWidth,
                  "While the user types, an open pane follows the first result")
        try await stage.search("harbour")
        try check(model.shown == text, "It goes on following")
        stage.point(at: pinned)
        try await stage.pass(0.18)
        stage.clips.copied("Something else", at: 8_000)
        try await stage.settle()
        try check(model.shown == pinned, "Pointing can show another row, and news elsewhere doesn't take it away")
        try await stage.search("nothing like this")
        try check(model.results.isEmpty && model.chosen == nil && !model.press(.enter),
                  "Return copies nothing when nothing matches, whatever the pane shows")
        model.closed()
        try await stage.open()
        try check(!model.isSearching && model.query.isEmpty && model.rows.count == 7,
                  "The next opening starts without the search")
        try await stage.search("harbour")
        try check(model.pane == .closed, "Typing doesn't open a closed pane")
        await stage.finish()
    }

    private static func checkLateResults(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ferries = stage.clips.copied("Harbour Ferries", at: 30), harbour = stage.clips.copied("Harbour", at: 40)
        stage.clips.holdsSearches = true
        /// Types a search and waits until it is under way.
        func type(_ text: String) async throws {
            model.query = text
            try await waitUntil("search for \(text)") { stage.clips.searches.last?.query == text }
        }
        try await stage.open()
        try await type("harbour")
        try check(model.isLookingUp && model.rows.map(\.id) == [harbour, ferries],
                  "Until the first results are in, the list stays as it was")
        try await type("harbour f")
        stage.clips.answerSearches(for: "harbour f")
        try await waitUntil("second results") { !model.isLookingUp }
        stage.clips.answerSearches(for: "harbour")
        try await stage.settle()
        try check(model.results.map(\.id) == [ferries], "Results for an older query that arrive late change nothing")

        try await type("harbour")
        try check(model.results.map(\.id) == [ferries], "The results on view stay until the next ones are in")
        try check(model.press(.enter), "Return can be pressed before the results are in")
        try await stage.settle()
        try check(model.copied == nil && stage.boardText == nil, "It doesn't copy a result of the query before")
        stage.clips.answerSearches(for: "harbour")
        try await waitUntil("copied") { model.copied != nil }
        try check(model.copied == .row(harbour) && stage.boardText == "Harbour", "It copies the first result once they are in")
        try await stage.pass(0.38)
        try check(stage.closings == 1, "Then the window closes")

        try await stage.open()
        stage.board.clearContents()
        try await type("ferries")
        _ = model.press(.enter)
        try await type("ferrie")
        stage.clips.answerSearches(for: "ferries")
        stage.clips.answerSearches(for: "ferrie")
        try await waitUntil("results") { !model.isLookingUp }
        try await stage.settle()
        try check(model.copied == nil && stage.boardText == nil && model.results.map(\.id) == [ferries],
                  "Typing on takes an early Return back")
        try await type("trip")
        let trip = stage.clips.copied("Trip", at: 50)
        try await waitUntil("another look") { stage.clips.searches.filter { $0.query == "trip" }.count == 2 }
        stage.clips.answerLastSearch()
        try await waitUntil("new copy found") { model.results.map(\.id) == [trip] }
        stage.clips.answerSearches(for: "trip")
        try await stage.settle()
        try check(model.results.map(\.id) == [trip], "A look through the texts from before a new copy doesn't hide it again")
        try await type("quay")
        model.closed()
        stage.clips.answerSearches(for: "quay")
        try await stage.open()
        try check(!model.isSearching && model.results.isEmpty && model.rows.count == 3,
                  "Results that arrive after the window closed change nothing")
        stage.clips.answerSearches(for: "harbour")
        await stage.finish()
    }

    // MARK: Pausing

    private static func checkPausing(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        try check(!model.isPaused && !model.isBlocked, "Inkpluck starts out saving copies")
        model.setPaused(true)
        try await waitUntil("paused") { model.isPaused }
        try check(!model.isBlocked && stage.reader.automaticCollection == false, "Pause stops saving copies")
        model.setPaused(false)
        try await waitUntil("resumed") { !model.isPaused }
        try check(stage.reader.automaticCollection, "Resume starts it again")
        let start = Date()
        model.setPaused(true, for: 15)
        try await waitUntil("paused for a while") { model.isPaused }
        guard let end = stage.reader.pausedUntil else { throw CheckFailure("The pause has no end.") }
        let shown = end.formatted(date: .omitted, time: .shortened)
        try check((15 * 60...16 * 60).contains(end.timeIntervalSince(start)) && Calendar.current.component(.second, from: end) == 0 &&
                  stage.reader.pauseText == "Paused until \(shown)",
                  "A pause for 15 minutes lasts at least that long, and ends when the clock shows the time that the bar names")
        let blind = ClipboardModel(reader: PanelModel(pasteboard: stage.board), clips: stage.clips,
                                   preferences: stage.preferences, pasteboard: stage.board, clock: stage.clock)
        try check(blind.isBlocked && !blind.isPaused, "Without access to the clipboard it says so instead of Paused")
        await stage.finish()
    }

    // MARK: Old items

    private static func checkOldItems(_ root: URL) async throws {
        // The pictures are from 2001.
        let stage = try await Stage(root, pictures: 3)
        let model = stage.model, ids = stage.pictures.ids, store = stage.pictures.store
        func copied(_ text: String, daysAgo days: Double) -> UUID {
            stage.clips.copied(text, at: Date().timeIntervalSinceReferenceDate - days * 86_400)
        }
        let texts = [copied("Harbour", daysAgo: 0.9), copied("Old Quay", daysAgo: 6.9), copied("Skerry", daysAgo: 27), copied("Lock Lane", daysAgo: 32)]
        func left(_ time: KeepTime) -> Int { texts.count - time.oldItems(in: stage.reader, stage.clips).count { !$0.isImage } }
        try check([KeepTime.day, .week, .month, .forever].map(left) == [1, 2, 3, 4], "A day, a week, a month and forever each keep what is younger")

        stage.clips.setPin(0, for: texts[3])
        await stage.reader.pinImage(ids[0], at: 1)
        try stage.copyPicture(1)
        try await waitUntil("a picture copied again") { stage.reader.historyEntries.first?.id == ids[1] }
        let everything = Set(texts + ids)
        func rows() -> Set<UUID> { Set((model.pinnedItems + model.recentItems).map(\.id)) }
        let cleaning = Task { await model.keepRemovingOldItems() }
        try await stage.settle()
        try await stage.pass(60)
        try check(rows() == everything, "Unless the user chooses a time, everything stays")
        await stage.reader.setKeepTime(.day)
        try await stage.open()
        try await stage.pass(60)
        try check(rows() == everything, "Nothing goes while the window is open")
        // This copy of Inkpluck hasn't heard of either.
        try store.setKeepTime(.forever)
        model.closed()
        try await stage.pass(60)
        try await waitUntil("the other choice") { stage.reader.keepTime == .forever }
        try check(rows() == everything, "Nothing goes either once another running copy keeps everything")
        await stage.reader.setKeepTime(.day)
        try store.setPin(2, for: ids[2])
        try await stage.pass(60)
        try await waitUntil("the old texts to go") { rows() == [texts[0], texts[3], ids[0], ids[1], ids[2]] }
        await stage.reader.pinImage(ids[2], at: nil)
        try await stage.pass(60)
        try await waitUntil("the old picture to go") { rows() == [texts[0], texts[3], ids[0], ids[1]] }
        let saved = try await store.snapshot().entries.map(\.id)
        try check(Set(saved) == [ids[0], ids[1]],
                  "Then the old items go, but none that is pinned, also in another running copy, and none that was copied again")
        cleaning.cancel()
        // The window opens, and the user pins an old picture, while the disk is read again.
        await stage.reader.pinImage(ids[0], at: nil)
        try store.setPin(3, for: ids[1])
        let opening = Task.immediate { await model.keepRemovingOldItems() }
        try await stage.open()
        model.togglePin(ids[0])
        try await stage.settle()
        try await waitUntil("the pin on disk") { (try? store.settings()) != nil && stage.reader.historyEntries.first { $0.id == ids[0] }?.pin != nil }
        let pinned = try await store.snapshot().entries.first { $0.id == ids[0] }?.pin
        try check(pinned != nil && rows().contains(ids[0]), "A picture pinned as the window opens stays, also while the disk is read again")
        opening.cancel()
        model.closed()
        await stage.finish()

        // Inkpluck was closed while they got old. Another running copy has pinned one of the texts.
        let board = NSPasteboard.forChecks(), clock = ManualReadingClock()
        defer { board.releaseGlobally() }
        let next = try await ReadingStage(root.appending(path: "closed"), images: 2, autostart: false)
        try next.store.setKeepTime(.day)
        let folder = root.appending(path: "closed-clips"), kept = ClipHistory(store: ClipStore(directory: folder))
        kept.start()
        for text in ["Pinned elsewhere", "Old Quay"] { kept.add(.text(text), at: .now - 2 * 86_400, limit: 200) }
        guard let elsewhere = kept.clips.first(where: { $0.title == "Pinned elsewhere" })?.id else { throw CheckFailure("No old text.") }
        _ = try ClipStore(directory: folder).update(elsewhere) { $0.clip.pin = 0 }
        let reader = PinChecks.makeModel(next.directory, board)
        let launched = ClipboardModel(reader: reader, clips: kept, preferences: stage.preferences, pasteboard: board, clock: clock)
        let launchCleaning = Task { await launched.keepRemovingOldItems() }
        try await stage.settle()
        reader.startHistory()
        try await waitUntil("both pictures") { reader.historyEntries.count == 2 }
        try await clock.pass(1)
        try await waitUntil("an empty history") { reader.historyEntries.isEmpty }
        try check(kept.clips.map(\.id) == [elsewhere], "What got old while Inkpluck was closed goes right after the launch, but not what another copy pinned")
        await kept.finish()
        launchCleaning.cancel()
        await reader.finishHistory()
        await next.finish()
    }

    /// The lists can be behind the disk, which decides.
    private static func checkOldOnDisk(_ root: URL) async throws {
        // The pictures are from 2001.
        let pictures = try await ReadingStage(root.appending(path: "pictures"), images: 3)
        let reader: PanelModel = pictures.model, ids = pictures.ids
        let folder = root.appending(path: "clips"), clips = ClipHistory(store: ClipStore(directory: folder)), other = ClipStore(directory: folder)
        clips.start()
        for text in ["Pinned elsewhere", "Copied again", "Old Quay"] { clips.add(.text(text), at: .now - 2 * 86_400, limit: 200) }
        try await waitUntil("three pictures") { reader.historySettingsReady && reader.historyEntries.count == 3 }
        guard let pinned = clips.clips.first(where: { $0.title == "Pinned elsewhere" })?.id else { throw CheckFailure("No old text.") }
        _ = try other.update(pinned) { $0.clip.pin = 0 }
        _ = try other.add(.text("Copied again"), at: .now, limit: 200)
        try pictures.store.setPin(1, for: ids[0])
        // Copied again in another app, just before the old ones go.
        pictures.board.clearContents()
        guard pictures.board.setData(try ReadingStage.picture(number: 1), forType: .png) else { throw CheckFailure("Could not copy a picture.") }
        await KeepTime.day.removeOldItems(from: reader, clips)
        let texts = try other.snapshot().clips.map(\.title), saved = try await pictures.store.snapshot()
        try check(Set(texts) == ["Pinned elsewhere", "Copied again"],
                  "When old texts go, one stays that another running copy has just pinned, or copied again")
        try check(Set(saved.entries.map(\.id)) == [ids[0], ids[1]], "So does a picture that was pinned there, or copied again a moment before")

        // Nothing here is pinned or copied again.
        let old = try await ReadingStage(root.appending(path: "all"), images: 2)
        try await waitUntil("two pictures") { old.model.historySettingsReady && old.model.historyEntries.count == 2 }
        await KeepTime.day.removeOldItems(from: old.model, clips)
        let settings = try old.store.settings()
        try check(old.model.historyEntries.isEmpty && settings.clearedAt == nil && settings.ignoredClipboard == nil,
                  "When every picture is old they all go, but not as a clear, which would refuse a copy that is on its way")
        await old.finish()

        // 1.0.0 drops every pin when it saves something, here just after this copy has read the list.
        let dropped = try await ReadingStage(root.appending(path: "dropped"), images: 2)
        try await waitUntil("two more pictures") { dropped.model.historySettingsReady && dropped.model.historyEntries.count == 2 }
        await dropped.model.pinImage(dropped.ids[0], at: 0)
        await dropped.model.setKeepTime(.day)
        try PinChecks.OldIndex.visit(dropped.directory.appending(path: "index.json"))
        await KeepTime.day.removeOldItems(from: dropped.model, clips)
        let left = try await dropped.store.snapshot().entries.map(\.id)
        try check(left == [dropped.ids[0]] && dropped.model.keepTime == .forever,
                  "A picture that the list shows as pinned stays if 1.0.0 has just dropped its pin on disk. After that nothing goes for its age")
        await dropped.finish()

        // The last thing that was copied is an old picture.
        let copied = try await ReadingStage(root.appending(path: "copied"), images: 1, autostart: false)
        copied.board.clearContents()
        guard copied.board.setData(try ReadingStage.picture(number: 0), forType: .png) else { throw CheckFailure("Could not copy a picture.") }
        copied.start()
        // The history is read again only after a launch has dealt with what it found on the clipboard.
        let wasThere = await copied.model.refreshHistory() && copied.model.historyEntries.map(\.id) == copied.ids
        await KeepTime.day.removeOldItems(from: copied.model, clips)
        let isGone = copied.model.historyEntries.isEmpty
        await copied.model.finishHistory()
        let relaunched = PinChecks.makeModel(copied.directory, copied.board)
        relaunched.startHistory()
        let staysAway = await relaunched.refreshHistory() && relaunched.historyEntries.isEmpty
        try check(wasThere && isGone && staysAway, "An old picture that goes while it is still on the clipboard doesn't come back at the next launch")
        await relaunched.finishHistory()
        await copied.finish()

        let ancient = Date(timeIntervalSinceReferenceDate: -1e12)
        // A copy goes at the top, so only its file can give it such a date.
        clips.add(.text("Before the year 1"), at: ancient, limit: 200)
        _ = try other.update(clips.clips[0].id) { $0.clip.date = ancient }
        clips.refresh()
        let added = try await pictures.store.insert(ImageImport.decode(.bytes(ReadingStage.picture(number: 5))), at: ancient)
        let index = pictures.directory.appending(path: "index.json")
        var file = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        file["entries"] = (file["entries"] as? [[String: Any]] ?? []).map { entry in
            entry["id"] as? String == added?.id.uuidString ? entry.merging(["date": ancient.timeIntervalSinceReferenceDate]) { $1 } : entry
        }
        try JSONSerialization.data(withJSONObject: file).write(to: index, options: .atomic)
        _ = await reader.refreshHistory()
        await KeepTime.forever.removeOldItems(from: reader, clips)
        try check(KeepTime.forever.oldItems(in: reader, clips).isEmpty && clips.clips.contains { $0.date == ancient } &&
                  reader.historyEntries.contains { $0.date == ancient }, "Forever keeps an item, whatever date a file gives it")
        await pictures.finish()
        await clips.finish()
    }

    /// Checks can't set the Mac's clock, so they hand the model what the clocks show.
    private static func checkClockAhead(_ root: URL) async throws {
        let day = 86_400.0
        let earlier = ClockReading(boot: "check", date: Date(timeIntervalSinceReferenceDate: 800_000_000), sinceStart: 1_000)
        func later(_ seconds: Double, ahead: Double = 0, boot: String = "check") -> ClockReading {
            ClockReading(boot: boot, date: earlier.date + seconds + ahead, sinceStart: earlier.sinceStart + seconds)
        }
        try check(later(8 * 3_600).drift(since: earlier) == 0 && later(60, ahead: 8 * day).drift(since: earlier) == 8 * day &&
                  later(60, ahead: 8 * day, boot: "next").drift(since: earlier) == nil,
                  "A night's sleep is no jump of the clock, a date put ahead is, and after a restart nothing can tell")
        let first = ClockReading.now
        try await Task.sleep(for: .milliseconds(50))
        try check(first.boot == HistoryMoment.bootSession && abs(ClockReading.now.drift(since: first) ?? 1) < 0.5,
                  "The Mac's clock and the one that goes on while it sleeps keep step")

        // The pictures are from 2001, and the texts are a few days old.
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, now = Date().timeIntervalSinceReferenceDate
        for days in [3.0, 2.0] { stage.clips.copied("From \(days) days ago", at: now - days * day) }
        func rows(_ model: ClipboardModel) -> Int { (model.pinnedItems + model.recentItems).count }
        var clocks = earlier
        model.readClocks = { clocks }
        let cleaning = Task { await model.keepRemovingOldItems() }
        try await stage.settle()
        await stage.reader.setKeepTime(.day)
        clocks = later(60, ahead: 8 * day)
        try await stage.pass(60)
        // The loop has looked once it sleeps again.
        try await waitUntil("the look") { stage.clock.sleepers(until: 120) == 1 }
        try check(rows(model) == 4, "When the Mac's date jumps ahead by more than the time to keep items, nothing goes for its age")
        clocks = later(120, ahead: 8 * day)
        try await stage.pass(60)
        try await waitUntil("the next look") { stage.clock.sleepers(until: 180) == 1 }
        try check(rows(model) == 4, "Nor at the next look")
        clocks = later(180)
        try await stage.pass(60)
        try await waitUntil("the old items to go") { rows(model) == 0 }
        try check(true, "Once the clock is right again, old items go")
        cleaning.cancel()
        try await stage.pass(60)
        await stage.finish()

        // The date was put ahead while Inkpluck was closed.
        let relaunch = try await Stage(root.appending(path: "launch"), pictures: 2)
        await relaunch.reader.setKeepTime(.day)
        relaunch.preferences.clocksAtLastLook = earlier
        clocks = later(3_600, ahead: 8 * day)
        relaunch.model.readClocks = { clocks }
        let launched = Task { await relaunch.model.keepRemovingOldItems() }
        try await waitUntil("the first look") { relaunch.clock.sleepers(until: 60) == 1 }
        try check(rows(relaunch.model) == 2, "So it is when the date was put ahead while Inkpluck was closed")
        launched.cancel()
        // Nothing can tell a date set wrong from one put right, so a hold lasts one launch at most.
        let next = Task { await relaunch.model.keepRemovingOldItems() }
        try await waitUntil("the old pictures to go") { rows(relaunch.model) == 0 }
        try check(true, "From the next launch on, the clock counts as right")
        next.cancel()
        try await relaunch.pass(60)
        await relaunch.finish()
    }

    // MARK: Pictures in the history

    /// Copying, pinning and removing pictures, through the functions that PanelModel offers for it.
    private static func checkPictures(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 3)
        let model = stage.model, ids = stage.pictures.ids
        let text = stage.clips.copied("Harbour Ferries", at: 1)
        try await stage.open()
        model.closePane()
        let order = model.rows.map(\.id)
        _ = model.press(.down)
        _ = model.press(.down)
        _ = model.press(.enter)
        try await waitUntil("picture copied") { model.copied != nil }
        try check(model.copied == .row(order[1]) && stage.board.data(forType: .png) != nil,
                  "Return on a chosen picture copies the picture itself")
        try await stage.settle()
        try check(model.rows.map(\.id) == order, "Its row keeps its place while the window is open")
        try await stage.pass(0.38)
        try await stage.open()
        try check(model.rows.first?.id == order[1] && model.shown == order[1],
                  "At the next opening it is on top and in the reader")
        model.click(order[1])
        stage.board.clearContents()
        model.copyShown()
        try await waitUntil("Copy Image") { model.copied == .shown }
        try check(stage.board.data(forType: .png) != nil && !model.isHeld && model.isOpen,
                  "Copy Image leaves the window open and lets the pane follow the pointer")

        model.togglePin(ids[0])
        model.togglePin(text)
        try await waitUntil("two pins") { model.pinnedItems.count == 2 }
        model.togglePin(ids[1])
        try await waitUntil("three pins") { model.pinnedItems.count == 3 }
        let pins = model.pinnedItems.map(\.id)
        try check(pins.first == ids[1], "A pinned picture goes on top of the pins, among texts and pictures alike")
        for turn in 0..<60 {
            let pins = model.pinnedItems.map(\.id)
            model.movePin(pins[2], above: pins[1])
            try await waitUntil("move \(turn)") { model.pinnedItems.map(\.id) == [pins[0], pins[2], pins[1]] }
        }
        try check(true, "60 moves between the same two pins keep their order, also when pictures are among them")
        model.closed()
        let newest = stage.reader.historyEntries.max { $0.date < $1.date }
        if let newest, newest.pin == nil {
            model.togglePin(newest.id)
            try await waitUntil("newest pinned") { model.pinnedItems.contains { $0.id == newest.id } }
        }
        try await stage.open()
        try check(model.shown == newest?.id && model.item(model.shown)?.pin != nil,
                  "The window also opens with a pinned picture, when that is the newest copy")

        model.delete(ids[0])
        try check(model.item(ids[0]) == nil && stage.reader.historyEntries.contains { $0.id == ids[0] },
                  "A deleted picture is kept for Undo")
        model.undoDelete()
        try check(model.item(ids[0]) != nil, "Undo brings it back")
        model.delete(ids[0])
        model.delete(ids[1])
        try check(model.item(ids[0]) == nil && model.item(ids[1]) == nil,
                  "After a second delete, the first picture stays hidden while it is being removed")
        model.closed()
        try check(model.item(ids[0]) == nil && model.item(ids[1]) == nil, "So does the second when the window closes")
        try await waitUntil("pictures removed") { stage.reader.historyEntries.map(\.id) == [ids[2]] }
        try check(model.rows.map(\.id).contains(ids[2]) && model.isEmpty == false, "Both pictures are gone from the history")

        try await stage.open()
        model.delete(ids[2])
        try stage.copyPicture(2)
        try await waitUntil("deleted picture copied again") { model.item(ids[2]) != nil }
        try await stage.pass(8)
        try check(stage.reader.historyEntries.map(\.id) == [ids[2]] && model.deleted == nil,
                  "A deleted picture that is copied again before Undo ends stays")

        model.delete(ids[2])
        model.commitDeletion()
        await stage.reader.stopHistoryCapture()?.value
        let left = try await stage.pictures.store.snapshot().entries
        try check(left.isEmpty, "Quitting right after removing a picture still removes it")
        await stage.finish()
    }

    private static func checkPictureText(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 2)
        let model = stage.model, picture = stage.pictures.ids[0]
        stage.preferences.startsWithNewestPicture = false
        try await stage.open()
        func copyAllText() async throws {
            let actions = model.item(picture).map { RowAction.groups(for: $0, in: model).flatMap(\.self) }
            guard let action = actions?.first(where: { $0.name == "Copy All Text" }) else { throw CheckFailure("No Copy All Text.") }
            action.run()
            try await stage.settle()
        }
        let searched = await stage.reader.transcript(of: picture)
        try await copyAllText()
        try check(searched == "indexed" && stage.boardText == nil && model.copied == nil && model.shown == picture && model.isHeld,
                  "Copy All Text opens a picture that has only the search's text, instead of copying that")
        try await stage.read(0)
        try await waitUntil("the saved reading") { stage.pictures.hasSavedReading(0) }
        try await copyAllText()
        try check(stage.boardText == "ALPHA BETA" && model.copied == .row(picture),
                  "Once the picture has been read it copies the text as printed")
        await stage.finish()
    }

    private static func checkFailures(_ root: URL) async throws {
        let stage = try await Stage(root, pictures: 1)
        let model = stage.model, picture = stage.pictures.ids[0]
        let image = stage.pictures.folder(0).appending(path: "image.png")
        func lock(_ isLocked: Bool) throws { try FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: image.path) }
        try await stage.open()
        try lock(true)
        model.delete(picture)
        model.closed()
        try await waitUntil("the failure") { stage.reader.historyNotice != nil }
        try lock(false)
        try await stage.open()
        try check(model.item(picture) != nil && stage.reader.historyNotice?.hasPrefix("Couldn’t delete from history.") == true,
                  "A picture that couldn't be deleted as the window closed is back at the next opening, with the reason")
        model.closed()
        try check(stage.reader.historyNotice == nil, "The reason is said once")
        await stage.finish()
    }

    // MARK: Speed

    private static func checkSpeed(_ root: URL) async throws {
        let stage = try await Stage(root)
        let model = stage.model
        let ids = (0..<700).map { stage.clips.copied("Trip \($0) from the harbour", at: Double($0)) }
        for id in ids[0..<12] { stage.clips.setPin(Double.random(in: 0...1), for: id) }
        try await stage.open()
        try await stage.search("trip")
        _ = model.rows
        let clock = ContinuousClock()
        let reads = clock.measure {
            for id in ids { _ = (model.item(id), model.rows, model.results, model.chosen == id, model.numberedRows) }
        }
        let change = clock.measure {
            stage.clips.setPin(0.5, for: ids[300])
            _ = model.rows
        }
        print("INFO 700 items: \(reads) for 700 rows reading the list, \(change) for the list after a change")
        try check(model.results.count == 700 && reads < .milliseconds(100),
                  "With 700 items, 700 rows reading the list take under a tenth of a second")

        for (change, what) in [
            ({ stage.clips.copied("Trip again", at: 9_000) }, "new copy"), ({ model.delete(ids[1]) }, "deletion"),
            ({ model.filter = .images }, "filter"), ({ model.query = "" }, "cleared search"),
            ({ model.showsAllPins = true }, "longer list of pins")
        ] as [(() -> Void, String)] {
            let told = EventList()
            _ = model.rows
            withObservationTracking { _ = model.rows } onChange: { told.add(what) }
            change()
            guard told.all == [what] else { throw CheckFailure("A view that read the list didn't hear of a \(what).") }
        }
        try check(true, "A view that read the list hears of every change to it")
        await stage.finish()
    }
}
