import AppKit
import Observation

/// The clipboard window: its list, its search, and the side pane beside the list. The reader for pictures is PanelModel.
@MainActor
@Observable
final class ClipboardModel {
    enum Filter: CaseIterable { case all, text, images }

    /// What the side pane shows.
    enum Pane: Equatable { case closed, text, reader }

    /// What has just been copied, for the tick on its row or on the button for what the pane shows. The reader says itself
    /// when it has copied text.
    enum Copied: Equatable { case row(UUID), shown }

    enum Key: Equatable {
        case up, down, enter, space, escape, tab, number(Int), pin, delete, copy
    }

    /// Seconds to rest on a row before the pane opens, and to point at another row before it changes.
    static let openingDelay = 0.7
    static let changingDelay = 0.18
    /// How long a row says Copied before the window closes, and a button in the pane before it goes back to normal.
    static let rowFeedback = 0.38
    /// After Return and ⌘1 to ⌘9 the window goes before the next key, such as ⌘V, which is meant for the app in front.
    static let keyFeedback = 0.05
    static let buttonFeedback = 1.3
    /// How long Undo is offered.
    static let undoTime = 8.0
    /// Pins take at most this many rows until the user asks for the rest.
    static let pinnedRows = 3

    let reader: PanelModel
    let clips: ClipHistory
    let preferences: Preferences
    let pages = PDFPages()
    @ObservationIgnored let pasteboard: NSPasteboard
    @ObservationIgnored private let clock: any ReadingClock
    /// Closes the window. The app sets it.
    @ObservationIgnored var closeWindow: () -> Void = {}
    /// The window last closed after Return or ⌘1 to ⌘9, so the next key, such as ⌘V, is meant for the app in front.
    @ObservationIgnored private(set) var closedByKey = false
    @ObservationIgnored var openAddress: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    @ObservationIgnored var revealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    /// What the Mac's clocks show. Checks replace it, as they can't set the Mac's clock.
    @ObservationIgnored var readClocks: () -> ClockReading = { .now }

    // MARK: State

    private(set) var isOpen = false
    /// The item in the side pane.
    private(set) var shown: UUID?
    /// The pane stays on its item while the pointer moves over other rows.
    private(set) var isHeld = false
    /// The keyboard is in the picture rather than in the list.
    var readerHasKeyboard = false
    private(set) var copied: Copied?
    /// The item Undo would bring back.
    private(set) var deleted: ClipboardItem?
    /// A file that couldn't be copied, so its row says File missing.
    private(set) var missing: Set<UUID> = []
    /// Files that didn't answer in time when they were used, as when a disk or a server has stopped answering. Their row says to
    /// try again and keeps its buttons, until a later look at them answers.
    private(set) var notAnswering: Set<UUID> = []
    var showsAllPins = false
    var filter: Filter = .all {
        didSet {
            guard filter != oldValue else { return }
            picked = nil
        }
    }
    var query = "" { didSet { if query != oldValue { queryChanged() } } }
    /// An item is being dragged out of the window, which then stays open.
    private(set) var isDragging = false
    /// The pane has shown a picture since it opened, so the window keeps the reader's width for texts too.
    private(set) var keepsReaderWidth = false
    /// The item whose text is being edited in the pane. The limit for texts doesn't take it meanwhile.
    private(set) var editing: UUID? { didSet { clips.editing = editing } }
    /// The text in the pane's editor.
    @ObservationIgnored var editedText: () -> String? = { nil }

    /// The row picked with the arrow keys, until the user types.
    private var picked: UUID?
    /// Space then shows the chosen row instead of typing a space.
    var isChoosing: Bool { picked != nil }
    /// Deleted pictures stay hidden until the history has let go of them.
    private var leaving: Set<UUID> = []
    /// The query as the search uses it, and the one that `clipMatches` belongs to.
    private var term = ""
    private var matchedTerm = ""
    private var clipMatches: Set<UUID> = []
    /// What the last finished search found. It stays on view until the next results are in, so the list doesn't flicker.
    @ObservationIgnored private var found: Set<UUID> = []
    /// The search that `found` belongs to. The rows mark its words, so the marks change together with the results.
    @ObservationIgnored private var foundTerm = ""
    /// Original texts of matching pictures, for the words shown in search results.
    private var transcripts: [UUID: String] = [:]
    /// Each row's words around the match, and the query they belong to. They go with the transcripts when the search ends.
    @ObservationIgnored private var rowMatches: [UUID: (text: String, room: Int, match: SearchMatch?)] = [:]
    @ObservationIgnored private var rowMatchesTerm = ""
    @ObservationIgnored private var matching: Task<Void, Never>?
    /// Return, pressed before the results were in.
    @ObservationIgnored private var returning: Task<Void, Never>?
    /// The first result that the pane has followed.
    @ObservationIgnored private var followed: UUID?
    @ObservationIgnored private var pointing: Task<Void, Never>?
    @ObservationIgnored private var feedback: Task<Void, Never>?
    @ObservationIgnored private var undoEnd: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    /// The row under the pointer.
    @ObservationIgnored private var pointed: UUID?
    /// Nothing opens by itself until the pointer has moved, as it may already rest on a row when the window opens.
    @ObservationIgnored private var pointerMoved = false
    /// Copies made before the window opened can still be on their way into history. Nil once the user has done something.
    @ObservationIgnored private var arrivalsUntil: Date?
    /// Each row's date when it first appeared. Rows keep their place while the window is open, also when one is copied again.
    @ObservationIgnored private var firstDates: [UUID: Date] = [:]
    /// The reader's work when its picture was shown, and when it was last copied.
    @ObservationIgnored private var workAtShowing = 0
    @ObservationIgnored private var workAtCopying = 0
    /// Goes up when the window closes, so a copy that finishes late leaves the next visit alone.
    @ObservationIgnored private var visit = 0
    @ObservationIgnored private var savedListing: Listing?
    private var listingVersion = 0

    init(reader: PanelModel, clips: ClipHistory, preferences: Preferences,
         pasteboard: NSPasteboard = .general, clock: any ReadingClock = SystemReadingClock()) {
        self.reader = reader
        self.clips = clips
        self.preferences = preferences
        self.pasteboard = pasteboard
        self.clock = clock
        reader.historyChanged = { [weak self] in self?.historyChanged() }
        clips.answeredAgain = { [weak self] in self?.filesAnswered($0) }
        pages.show = { [weak self] pixels, scale, id in self?.reader.showPage(pixels, pixelsPerPoint: scale, id: id) }
        pages.hide = { [weak self] in self?.reader.closePages() }
    }

    // MARK: The list

    /// The rows, in order. Every row asks for them, so they are worked out again only once something in them has changed.
    private struct Listing {
        var items: [UUID: ClipboardItem] = [:]
        var pins: [ClipboardItem] = []
        var visiblePins: [ClipboardItem] = []
        var recent: [ClipboardItem] = []
        var rows: [ClipboardItem] = []
        /// Where each item is in `rows`.
        var places: [UUID: Int] = [:]
    }

    /// Reading the version passes every change on to the views, also those that only ever get the saved listing.
    private var listing: Listing {
        _ = listingVersion
        if let savedListing { return savedListing }
        let made = withObservationTracking { makeListing() } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.savedListing = nil
                self?.listingVersion += 1
            }
        }
        savedListing = made
        return made
    }

    private func makeListing() -> Listing {
        let items = storedItems.filter { !isHidden($0) }
        if isOpen { for item in items where firstDates[item.id] == nil { firstDates[item.id] = item.date } }
        func date(_ item: ClipboardItem) -> Date { isOpen ? firstDates[item.id] ?? item.date : item.date }
        var made = Listing()
        made.items = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        made.pins = items.filter { $0.pin != nil }.sorted { a, b in
            a.pin == b.pin ? a.id.uuidString < b.id.uuidString : (a.pin ?? 0) < (b.pin ?? 0)
        }
        made.visiblePins = Array(made.pins.prefix(showsAllPins ? made.pins.count : Self.pinnedRows))
        made.recent = items.filter { $0.pin == nil }.sorted { a, b in
            let aDate = date(a), bDate = date(b)
            return aDate == bDate ? a.id.uuidString > b.id.uuidString : aDate > bDate
        }
        if isSearching {
            if !isLookingUp { (found, foundTerm) = (clipMatches.union(reader.historySearch?.matches ?? []), term) }
            made.rows = (made.pins + made.recent).filter { item in
                found.contains(item.id) && (filter == .all || item.isImage == (filter == .images))
            }
        } else {
            made.rows = made.visiblePins + made.recent
        }
        made.places = Dictionary(made.rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return made
    }

    private var storedItems: [ClipboardItem] {
        reader.historyEntries.map(ClipboardItem.image) + clips.clips.map(ClipboardItem.clip)
    }

    /// Deleted, unless it has been copied again since.
    private func isHidden(_ item: ClipboardItem) -> Bool {
        leaving.contains(item.id) || deleted.map { $0.id == item.id && item.date <= $0.date } == true
    }

    /// Every pinned item, in the user's order.
    var pinnedItems: [ClipboardItem] { listing.pins }
    /// Everything else, newest first.
    var recentItems: [ClipboardItem] { listing.recent }
    /// The pinned rows on view: at most three until the user asks for the rest.
    var visiblePins: [ClipboardItem] { listing.visiblePins }
    /// The search's results, pinned ones first.
    var results: [ClipboardItem] { isSearching ? listing.rows : [] }
    /// Every row on view, from top to bottom.
    var rows: [ClipboardItem] { listing.rows }
    var isEmpty: Bool { listing.items.isEmpty }
    func item(_ id: UUID?) -> ClipboardItem? { id.flatMap { listing.items[$0] } }
    /// The rows ⌘1 to ⌘9 copy: the newest nine, or the first nine results.
    var numberedRows: [UUID] { (isSearching ? results : recentItems).prefix(9).map(\.id) }

    /// The row that Return copies: the one picked with the arrow keys or, during a search, the first result, unless the user
    /// is at work on a picture.
    var chosen: UUID? {
        if let picked, listing.places[picked] != nil { return picked }
        return isSearching && !isHeld && !hasFreshSelection ? results.first?.id : nil
    }

    // MARK: Searching

    var isSearching: Bool { !term.isEmpty }
    /// The results for the query are still on their way.
    var isLookingUp: Bool { isSearching && (matchedTerm != term || reader.historySearch?.isSearching == true) }

    /// The search whose results are on view, as TranscriptIndex prepares it. Empty when there is none.
    var shownTerm: String {
        _ = listing
        return isSearching ? foundTerm : ""
    }

    /// The words around a match in a picture, once its text has been looked up.
    func transcript(of id: UUID) -> String? { transcripts[id] }

    /// The words around the match in a row's text. Rows are drawn again at every move of the pointer, and finding the words
    /// goes through all of a picture's text, so they are kept until the query or the text changes.
    func rowMatch(_ id: UUID, query: String, in text: String, room: Int) -> SearchMatch? {
        if query != rowMatchesTerm { (rowMatches, rowMatchesTerm) = ([:], query) }
        if let saved = rowMatches[id], saved.room == room, saved.text == text { return saved.match }
        let match = SearchMatch(query, in: text, room: room)
        rowMatches[id] = (text, room, match)
        return match
    }

    private func queryChanged() {
        finishEditing()
        if !isSearching { found = Set(rows.map(\.id)) }
        term = TranscriptIndex.normalize(query)
        returning?.cancel()
        matching?.cancel()
        reader.historySearch?.query = query
        picked = nil
        arrivalsUntil = nil
        listScrolled()
        guard isSearching else {
            clipMatches = []
            matchedTerm = ""
            foundTerm = ""
            transcripts = [:]
            rowMatches = [:]
            filter = .all
            return
        }
        // Like the arrow keys, typing moves on from what the pane shows.
        followed = nil
        isHeld = false
        readerHasKeyboard = false
        workAtShowing = reader.workCount
        lookThroughClips()
    }

    private func lookThroughClips() {
        matching?.cancel()
        matching = Task { [weak self, clips, term] in
            let found = await clips.matches(term)
            guard !Task.isCancelled, let self else { return }
            clipMatches = found
            matchedTerm = term
        }
    }

    private var firstResult: UUID? { isLookingUp ? nil : results.first?.id }

    /// While the user types, an open pane follows the first result.
    private func follow(_ result: UUID?) {
        guard let result, result != followed else { return }
        followed = result
        if pane != .closed, chosen == result, editing == nil { show(result) }
    }

    /// Looks up the text of a matching picture, for its row in the results.
    func loadTranscript(of id: UUID) async {
        guard transcripts[id] == nil, let text = await reader.transcript(of: id), isSearching else { return }
        transcripts[id] = text
    }

    // MARK: Opening and closing

    func opened() {
        guard !isOpen else { return }
        firstDates = [:]
        isOpen = true
        missing = []
        notAnswering = []
        closedByKey = false
        listScrolled()
        reader.opened()
        // Opening checks the clipboard once more, so a copy made just before counts as made before.
        arrivalsUntil = Date()
        showNewestPicture()
        watch({ [clips] in clips.clips }) { [weak self] _ in self?.clipsChanged() }
        watch({ [weak self] in self?.firstResult }) { [weak self] in self?.follow($0) }
    }

    func closed() {
        guard isOpen else { return }
        // What was copied in the window right before it closes was still copied in Inkpluck.
        reader.checkClipboard()
        for watcher in watchers { watcher.cancel() }
        watchers = []
        feedback?.cancel()
        commitDeletion()
        closePane()
        pages.forget()
        query = ""
        filter = .all
        showsAllPins = false
        picked = nil
        copied = nil
        isDragging = false
        visit += 1
        isOpen = false
        // From now on copies come from other apps again.
        reader.checkClipboard()
        reader.dismissed()
    }

    /// Passes on a value now and whenever it may have changed, until the window closes.
    private func watch<Value: Sendable>(_ value: @escaping @MainActor @Sendable () -> Value,
                                        _ act: @escaping @MainActor (Value) -> Void) {
        watchers.append(Task { for await value in Observations(value) where !Task.isCancelled { act(value) } })
    }

    private func historyChanged() {
        itemsChanged()
        showNewestPicture()
    }

    private func clipsChanged() {
        itemsChanged()
        if isSearching { lookThroughClips() }
    }

    private func itemsChanged() {
        if shown != nil, pane == .closed { closePane() }
        listScrolled()
    }

    /// With a picture as the newest copy, the window opens with it in the reader. Not once the user has started on anything.
    private func showNewestPicture() {
        guard isOpen, let until = arrivalsUntil, preferences.startsWithNewestPicture, !hasFreshSelection,
              case .image(let entry)? = listing.items.values.max(by: { $0.date < $1.date }),
              entry.thumbnail != nil, entry.date <= until else { return }
        show(entry.id)
        // A still newer picture may follow.
        arrivalsUntil = until
    }

    // MARK: The side pane

    var pane: Pane {
        guard let item = item(shown) else { return .closed }
        return item.isImage || item.isPDF ? .reader : .text
    }

    func show(_ id: UUID, hold: Bool = false) {
        pointing?.cancel()
        arrivalsUntil = nil
        guard let item = item(id) else { return }
        guard shown != id else {
            if hold { isHeld = true }
            // The reader then tries a picture again that it couldn't read.
            if hold, item.isImage { reader.selectHistory(id) }
            return
        }
        leaveShown()
        shown = id
        isHeld = hold
        if item.isImage || item.isPDF { keepsReaderWidth = true }
        if item.isImage {
            reader.selectHistory(id)
        } else if item.isPDF {
            openPDF(id)
        }
        workAtShowing = reader.workCount
    }

    /// A look at its file that took too long isn't taken for a missing file.
    private func openPDF(_ id: UUID) {
        pages.open(id) { [clips] in await clips.fileStates(of: id).map { $0.first ?? .missing } }
    }

    func closePane() {
        pointing?.cancel()
        arrivalsUntil = nil
        leaveShown()
        shown = nil
        isHeld = false
        keepsReaderWidth = false
    }

    private func leaveShown() {
        finishEditing()
        readerHasKeyboard = false
        if pages.clip != nil { pages.close() }
        // A button's tick goes with its item. A row's stays until the window closes.
        if case .row? = copied {} else { copied = nil }
    }

    /// The button in the search bar: opens the pane on the chosen row, or on the first.
    func togglePane() {
        if pane != .closed { closePane() } else if let id = chosen ?? rows.first?.id { show(id, hold: true) }
    }

    /// The user selected or edited something since the picture was shown. A selection saved on an earlier visit doesn't count.
    private var hasFreshSelection: Bool { pane == .reader && reader.canCopySelection && reader.workCount > workAtShowing }
    /// The same, not copied yet. The pane then doesn't follow the pointer.
    var hasUncopiedWork: Bool { hasFreshSelection && reader.workCount > workAtCopying }
    /// Return and ⌘C copy the selection rather than a whole item.
    private var isSelectionCurrent: Bool {
        hasFreshSelection || (pane == .reader && readerHasKeyboard && reader.canCopySelection)
    }

    // MARK: Pointing

    /// The pointer moved inside the window.
    func pointerDidMove() {
        guard !pointerMoved else { return }
        pointerMoved = true
        if let id = pointed {
            pointed = nil
            point(at: id)
        }
    }

    /// The pointer moves on a row, but not on one of the row's own buttons. Only the first call for a row starts the wait. So
    /// moving on within the row doesn't start it again, and a pane closed with Esc stays closed until the pointer reaches
    /// another row.
    func point(at id: UUID) {
        guard id != pointed else { return }
        pointing?.cancel()
        pointed = id
        guard pointerMoved, followsPointer(to: id) else { return }
        let delay = pane == .closed ? Self.openingDelay : Self.changingDelay
        pointing = Task { [weak self, clock] in
            try? await clock.sleep(seconds: delay)
            guard !Task.isCancelled, let self, followsPointer(to: id) else { return }
            show(id)
        }
    }

    private func followsPointer(to id: UUID) -> Bool {
        isOpen && preferences.opensPaneOnHover && shown != id && !isHeld && !hasUncopiedWork && editing == nil && !isDragging
    }

    /// The pointer left the rows, or reached a row's button or the pane.
    func stopPointing() {
        pointing?.cancel()
        pointed = nil
    }

    /// Other rows came under the pointer without it moving.
    func listScrolled() {
        stopPointing()
        pointerMoved = false
    }

    // MARK: Copying

    /// A click on a row. Pictures open in the reader. Everything else is copied, and the window closes.
    func click(_ id: UUID) {
        guard let item = item(id) else { return }
        guard item.isImage else { return copyAndClose(id) }
        picked = nil
        show(id, hold: true)
    }

    /// Copies an item, ticks its row and closes the window. A file that is gone stays in view and says so.
    func copyAndClose(_ id: UUID, plain: Bool = false, after feedback: Double = rowFeedback) {
        copy(id, plain: plain) { [weak self] in self?.confirm(.row(id), closingAfter: feedback) }
    }

    private func copy(_ id: UUID, plain: Bool = false, then finish: @escaping () -> Void) {
        // The row of the text being edited copies what is in the editor. With another row the edit is saved as the window closes,
        // as saving it can take away a row with the same text.
        if id == editing { finishEditing() }
        guard let item = item(id) else { return }
        pointing?.cancel()
        let visit = visit, version = pasteboard.changeCount
        Task {
            let done = item.isImage ? await reader.copyPicture(id) : await clips.copy(id, plain: plain, to: pasteboard)
            guard visit == self.visit else { return }
            if done {
                missing.remove(id)
                notAnswering.remove(id)
                finish()
            } else if item.clip?.kind == .files, pasteboard.changeCount == version {
                foundNoFiles(id, answered: !clips.unanswered.contains(id))
            }
        }
    }

    /// The reader's buttons. The window stays open, and the pane follows the pointer again.
    func copySelection() { copySelection(closingAfter: nil) }

    private func copySelection(closingAfter delay: Double?) {
        guard reader.canCopySelection, reader.copy(all: false) else { return }
        confirm(nil, closingAfter: delay)
    }

    func copyAllText() {
        guard reader.canCopyAll, reader.copy(all: true) else { return }
        confirm(nil)
    }

    /// The whole picture, or the PDF's file.
    func copyShown() {
        guard let item = item(shown) else { return }
        copy(item.id) { [weak self] in
            self?.confirm(item.isImage || item.isPDF ? .shown : .row(item.id))
        }
    }

    /// Copies something worked out from an item, such as a file's path or the text of a picture, and closes the window.
    func copyText(_ text: String, from id: UUID) {
        guard !text.isEmpty else { return }
        pointing?.cancel()
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) { confirm(.row(id), closingAfter: Self.rowFeedback) }
    }

    private func confirm(_ what: Copied?, closingAfter delay: Double? = nil) {
        feedback?.cancel()
        copied = what
        if case .row? = what {} else {
            isHeld = false
            workAtCopying = reader.workCount
        }
        feedback = Task { [weak self, clock] in
            try? await clock.sleep(seconds: delay ?? Self.buttonFeedback)
            guard !Task.isCancelled, let self else { return }
            copied = nil
            if delay != nil {
                closedByKey = delay == Self.keyFeedback
                closeWindow()
            }
        }
    }

    // MARK: Keyboard

    /// Returns false for a key the window doesn't use now, which then does what it normally does.
    func press(_ key: Key) -> Bool {
        returning?.cancel()
        arrivalsUntil = nil
        // A text being edited gets every other key.
        guard editing == nil || key == .escape else { return false }
        switch key {
        case .up, .down:
            guard !readerHasKeyboard else { return false }
            choose(key)
        case .enter:
            if isSelectionCurrent {
                copySelection(closingAfter: Self.keyFeedback)
            } else if isLookingUp, picked == nil, !isHeld {
                returnWhenFound()
            } else if let subject {
                copyAndClose(subject, after: Self.keyFeedback)
            } else {
                return false
            }
        case .space:
            guard !readerHasKeyboard else { return false }
            if isChoosing, let chosen {
                if shown == chosen { closePane() } else { show(chosen, hold: true) }
            } else if !isSearching, let first = item(shown)?.id ?? rows.first?.id {
                // Before any arrow key, Space starts on the row in the pane, or else on the top row, where Down would start.
                // During a search it is a space in the query.
                picked = first
                if shown == first { closePane() } else { show(first, hold: true) }
            } else {
                return false
            }
        case .escape:
            escape()
        case .tab:
            guard readerHasKeyboard || showsPicture else { return false }
            readerHasKeyboard.toggle()
        case .number(let number):
            guard numberedRows.indices.contains(number - 1) else { return false }
            copyAndClose(numberedRows[number - 1], after: Self.keyFeedback)
        case .pin:
            guard let id = subject ?? rowUnderPointer else { return false }
            togglePin(id)
        case .delete:
            guard let id = subject ?? rowUnderPointer else { return false }
            delete(id)
        case .copy:
            if isSelectionCurrent {
                copySelection()
            } else if let subject, subject == shown {
                copyShown()
            } else if let subject {
                copy(subject) { [weak self] in self?.confirm(.row(subject)) }
            } else {
                return false
            }
        }
        return true
    }

    /// The picture that ⌘S saves.
    var subjectPicture: HistoryEntry? {
        guard editing == nil, case .image(let entry)? = subject.flatMap(item) else { return nil }
        return entry
    }

    /// The picture in the pane is there or on its way, so it can take the keyboard.
    private var showsPicture: Bool {
        guard pane == .reader else { return false }
        if item(shown)?.isPDF == true { return pages.state == .ready }
        if case .reading = reader.phase { return true }
        return reader.activeHistoryID == shown
    }

    /// The item that keys act on: the chosen row, or else the one in the pane. While the keyboard is in the picture, the one
    /// in the pane, as no row looks chosen then.
    private var subject: UUID? {
        if readerHasKeyboard, let shown = item(shown)?.id { return shown }
        return chosen ?? (isSearching && !isHeld ? nil : item(shown)?.id)
    }
    private var rowUnderPointer: UUID? { pointerMoved ? item(pointed)?.id : nil }

    /// The arrow keys go on from the chosen row, or from the one in the pane.
    private func choose(_ key: Key) {
        let rows = rows
        guard !rows.isEmpty else { return }
        pointing?.cancel()
        let next = switch ((chosen ?? shown).flatMap { listing.places[$0] }, key) {
        case (let place?, .down): min(place + 1, rows.count - 1)
        case (let place?, _): max(place - 1, 0)
        case (nil, .down): 0
        case (nil, _): rows.count - 1
        }
        picked = rows[next].id
        if pane != .closed { show(rows[next].id) }
    }

    private func returnWhenFound() {
        returning = Task { [weak self] in
            for await looking in Observations({ [weak self] in self?.isLookingUp == true }) where !looking {
                if !Task.isCancelled { _ = self?.press(.enter) }
                return
            }
        }
    }

    /// One step back each time: the selection, the pane, the search, the window.
    func escape() {
        if editing != nil { cancelEditing() }
        else if hasFreshSelection { clearReaderSelection() }
        else if pane != .closed { closePane() }
        else if !query.isEmpty { query = "" }
        else { closeWindow() }
    }

    func clearReaderSelection() {
        if reader.isSelectingCells { while reader.removeNewestSelection() {} } else { reader.clearAllFragments() }
    }

    // MARK: Pins

    func togglePin(_ id: UUID) {
        guard let item = item(id) else { return }
        if item.pin != nil {
            setPin(nil, for: item)
        } else {
            // New pins go on top, where they are on view also when there are more than three.
            setPin((pinnedItems.first?.pin ?? 1) - 1, for: item)
        }
    }

    /// Moves a pinned item above another one, or below the last one on view.
    func movePin(_ id: UUID, above other: UUID?) {
        guard id != other, let item = item(id), item.pin != nil else { return }
        var pins = pinnedItems.filter { $0.id != id }
        let position = other.flatMap { other in pins.firstIndex { $0.id == other } } ?? visiblePins.count { $0.id != id }
        let before = position > 0 ? pins[position - 1].pin : nil
        let after = position < pins.count ? pins[position].pin : nil
        let rank = switch (before, after) {
        case (let before?, let after?): (before + after) / 2
        case (nil, let after?): after - 1
        case (let before?, nil): before + 1
        case (nil, nil): 0.0
        }
        if rank == before || rank == after {
            // Halving the gap again and again runs out of numbers in the end. Then every pin gets a whole number.
            pins.insert(item, at: position)
            for (index, item) in pins.enumerated() { setPin(Double(index), for: item) }
        } else {
            setPin(rank, for: item)
        }
    }

    /// Pictures' changes start at once, so they happen in order, and also when Inkpluck quits right after. An unpin in a full list
    /// of texts takes the oldest one that isn't pinned with it, but not the one being edited.
    private func setPin(_ pin: Double?, for item: ClipboardItem) {
        switch item {
        case .image(let entry): Task.immediate { await reader.pinImage(entry.id, at: pin) }
        case .clip(let clip): clips.setPin(pin, for: clip.id, limit: preferences.textLimit, sparing: editing)
        }
    }

    // MARK: Deleting

    /// Hides an item at once and removes it once Undo is no longer offered.
    func delete(_ id: UUID) {
        guard let item = item(id) else { return }
        commitDeletion()
        arrivalsUntil = nil
        var next: UUID?
        if picked == id, let place = listing.places[id] {
            let rows = rows
            next = rows.indices.contains(place + 1) ? rows[place + 1].id : place > 0 ? rows[place - 1].id : nil
            // After the last row the arrow keys still count as used, or ⌥⌫ held on would go on into the search's words.
            if let next { picked = next }
        }
        if shown == id {
            // The open pane follows the chosen row.
            if let next { show(next) } else { closePane() }
        }
        deleted = item
        listScrolled()
        undoEnd = Task { [weak self, clock] in
            try? await clock.sleep(seconds: Self.undoTime)
            guard !Task.isCancelled else { return }
            self?.commitDeletion()
        }
    }

    func undoDelete() {
        undoEnd?.cancel()
        deleted = nil
        listScrolled()
    }

    /// Removes the hidden item for good. Closing the window does this too, and quitting has to.
    func commitDeletion() {
        undoEnd?.cancel()
        guard let item = deleted else { return }
        let isStillDeleted = storedItems.contains { $0.id == item.id && isHidden($0) }
        deleted = nil
        guard isStillDeleted else { return }
        if item.isImage {
            leaving.insert(item.id)
            Task.immediate {
                await reader.removeImages([item.id])
                leaving.remove(item.id)
            }
        } else {
            clips.remove([item.id])
        }
    }

    /// Removes items once they are older than the user wants to keep them, for as long as Inkpluck runs. Not while the window
    /// is open, as its rows stay where they are then. Nor once the Mac's clock has gone ahead by much more than the time that
    /// really passed, as when the date is set wrong, which makes every item look old: then nothing goes for its age until the
    /// clock is right again, or until the next launch. The last look before this launch counts too, unless the Mac restarted.
    /// Each look also sets the user's limit for pictures again where an older version has put it back to 499, and removes the one
    /// picture too many that 2.0.0 can leave.
    func keepRemovingOldItems() async {
        var agreed = preferences.clocksAtLastLook ?? readClocks()
        while !Task.isCancelled {
            await setChosenImageLimitAgain()
            await removeOnePictureTooMany()
            let clocks = readClocks(), drift = clocks.drift(since: agreed) ?? 0
            if abs(drift) <= ClockReading.leeway { agreed = clocks }
            preferences.clocksAtLastLook = clocks
            // Another running copy may have pinned one of them, or been told to keep everything. The window may open meanwhile.
            if drift <= ClockReading.leeway, !isOpen, !reader.keepTime.oldItems(in: reader, clips).isEmpty,
               await reader.refreshHistory(), !isOpen {
                clips.refresh()
                await reader.keepTime.removeOldItems(from: reader, clips)
            }
            // Right after the launch the pictures are still being read.
            try? await clock.sleep(seconds: reader.historySettingsReady ? 60 : 1)
        }
    }

    /// 2.0.0 and 1.0.0 know at most 499 pictures, and write that back over a larger limit when they open the history, also while
    /// this version runs. A larger one chosen in this version is then set again, as long as that removes nothing, so nothing is
    /// asked either.
    private func setChosenImageLimitAgain() async {
        // The pictures are read again only when the limit saved beside them is 499 and the one here isn't. So a look while
        // nothing has changed draws nothing again.
        if let chosen = preferences.chosenImageLimit, chosen > HistorySettings.limitForOlderVersions, reader.historySettingsReady,
           reader.imageLimit != HistorySettings.limitForOlderVersions,
           await reader.savedImageLimit() == HistorySettings.limitForOlderVersions {
            _ = await reader.refreshHistory()
        }
        guard reader.historySettingsReady, reader.storageConfirmation == nil, reader.imageLimit == HistorySettings.limitForOlderVersions,
              let chosen = preferences.chosenImageLimit, chosen > reader.imageLimit,
              reader.historyEntries.count(where: { $0.pin == nil }) <= chosen else { return }
        await reader.requestImageLimit(chosen)
    }

    /// 2.0.0 removes no picture when one is unpinned in a full history, so after the update there can be one picture too many, and
    /// then no new one is saved. The oldest goes, as 2.0.0 would have removed it at the next copy. Not while the window is open, as
    /// its rows stay where they are then. Nor where the limit may not be the user's own: at 499, where 2.0.0 leaves none too many,
    /// but which older versions write back over a larger limit, and 1.0.0 beside a picture whose pin it dropped; or beside a larger
    /// limit chosen in a later version, which this one can't keep.
    private func removeOnePictureTooMany() async {
        guard !isOpen, reader.imageLimit != HistorySettings.limitForOlderVersions,
              (preferences.chosenImageLimit ?? 0) <= HistorySettings.imageLimits.upperBound else { return }
        await reader.removeOnePictureTooMany()
    }

    // MARK: Editing a text

    func edit(_ id: UUID) {
        guard let clip = item(id)?.clip, clip.kind != .files else { return }
        show(id, hold: true)
        editing = id
    }

    func saveEdit(_ text: String) {
        guard let id = editing else { return }
        editing = nil
        guard !text.isEmpty else { return }
        clips.edit(id, text: text)
        if isSearching { lookThroughClips() }
    }

    /// Going on to something else saves the edit. Only Cancel and Esc throw it away.
    func finishEditing() {
        if editing != nil, let text = editedText() { saveEdit(text) }
        editing = nil
    }

    func cancelEditing() { editing = nil }

    // MARK: Dragging out

    /// An item leaves its row, so the pane closes at once, as it would cover the place to drop on. A piece of the text in the
    /// pane can be dragged too.
    func dragStarted(fromPane: Bool = false) {
        isDragging = true
        if !fromPane { closePane() }
    }

    /// After a successful drop the window closes. Otherwise it stays as it was.
    func dragEnded(dropped: Bool) {
        guard isDragging else { return }
        isDragging = false
        if dropped { closeWindow() }
    }

    // MARK: Files and links

    func openInBrowser(_ id: UUID) {
        guard item(id)?.clip?.kind == .link, let url = clips.text(of: id).flatMap(ClipKind.webAddress) else { return }
        if openAddress(url) { closeWindow() }
    }

    func showInFinder(_ id: UUID) { withFiles(of: id, revealFiles) }
    func openFile(_ id: UUID) { withFiles(of: id) { [openAddress] in for url in $0 { _ = openAddress(url) } } }

    /// Finds an item's files, hands them on and closes the window.
    private func withFiles(of id: UUID, _ act: @escaping ([URL]) -> Void) {
        let visit = visit
        Task {
            let states = await clips.fileStates(of: id)
            guard visit == self.visit else { return }
            let urls = states?.compactMap(\.url) ?? []
            guard !urls.isEmpty else { return foundNoFiles(id, answered: states != nil) }
            // An app in the sandbox can only pass on a file that it has access to itself.
            let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
            act(urls)
            accessed.forEach { $0.stopAccessingSecurityScopedResource() }
            closeWindow()
        }
    }

    /// A use of a row's files got none. If they answered they are gone, and the row says File missing. If not they may still be
    /// there, so the row says to try again.
    private func foundNoFiles(_ id: UUID, answered: Bool) {
        if answered {
            missing.insert(id)
            notAnswering.remove(id)
        } else {
            notAnswering.insert(id)
            missing.remove(id)
        }
    }

    /// The files of a clip that didn't answer have answered a later look: the row's own, the pane's or a use. So the row no longer
    /// says to try again, and a PDF that couldn't open for that opens now.
    private func filesAnswered(_ id: UUID) {
        if notAnswering.contains(id) { notAnswering.remove(id) }
        if pages.clip == id, pages.state == .notAnswering { openPDF(id) }
    }

    // MARK: Pausing

    var isPaused: Bool { !reader.automaticCollection && !reader.historyNeedsRepair && reader.historySettingsReady }

    /// A pause for some minutes lasts at least that long. It ends by itself when the clock shows the time that the bar names.
    func setPaused(_ paused: Bool, for minutes: Double? = nil) {
        let end = minutes.flatMap { Calendar.current.dateInterval(of: .minute, for: .now + $0 * 60)?.end }
        Task { await reader.setAutomaticCollection(!paused, pausedUntil: end) }
    }

    /// macOS doesn't let Inkpluck see what is copied.
    var isBlocked: Bool { !isPaused && !reader.backgroundAccessAllowed }
}
