import AppKit
import Observation

/// The clipboard window: its list, its search, and the side pane beside the list. The reader for pictures is PanelModel.
@MainActor
@Observable
final class ClipboardModel {
    enum Filter: CaseIterable { case all, text, images }

    /// What the side pane shows.
    enum Pane: Equatable { case closed, text, reader }

    /// What has just been copied, for the tick on its row or button.
    enum Copied: Equatable { case row(UUID), selection, allText, picture, file }

    enum Key: Equatable {
        case up, down, enter, space, escape, tab, number(Int), pin, delete, copy
    }

    /// Seconds to rest on a row before the pane opens, and to point at another row before it changes.
    static let openingDelay = 0.7
    static let changingDelay = 0.18
    /// How long a row says Copied before the window closes, and a button in the pane before it goes back to normal.
    static let rowFeedback = 0.38
    static let buttonFeedback = 1.3
    /// How long Undo is offered.
    static let undoTime = 8.0
    /// Pins take at most this many rows until the user asks for the rest.
    static let pinnedRows = 3

    let reader: PanelModel
    let clips: ClipHistory
    let preferences: Preferences
    let pages: PDFPages
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let clock: any ReadingClock
    /// Closes the window. The app sets it.
    @ObservationIgnored var closeWindow: () -> Void = {}
    @ObservationIgnored var openAddress: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    @ObservationIgnored var revealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

    // MARK: State

    private(set) var isOpen = false
    /// The item in the side pane.
    private(set) var shown: UUID?
    /// The pane stays on its item while the pointer moves over other rows.
    private(set) var isHeld = false
    /// The row chosen with the arrow keys.
    private(set) var chosen: UUID?
    /// The keyboard is in the picture rather than in the list.
    var readerHasKeyboard = false
    private(set) var copied: Copied?
    /// The item Undo would bring back.
    private(set) var deleted: ClipboardItem?
    /// A file that couldn't be copied, so its row says File missing.
    private(set) var missing: Set<UUID> = []
    var showsAllPins = false
    var filter: Filter = .all { didSet { if filter != oldValue { chosen = nil } } }
    var query = "" { didSet { if query != oldValue { queryChanged() } } }
    /// An item is being dragged out of the window, which then stays open.
    private(set) var isDragging = false
    /// The pane has shown a picture since it opened, so the window keeps the reader's width for texts too.
    private(set) var keepsReaderWidth = false
    /// The item whose text is being edited in the pane.
    private(set) var editing: UUID?

    @ObservationIgnored private var clipMatches: Set<UUID> = []
    private var matchesVersion = 0
    @ObservationIgnored private var matching: Task<Void, Never>?
    /// Original texts of matching pictures, for the words shown in search results.
    private var transcripts: [UUID: String] = [:]
    @ObservationIgnored private var pointing: Task<Void, Never>?
    @ObservationIgnored private var feedback: Task<Void, Never>?
    @ObservationIgnored private var undoEnd: Task<Void, Never>?
    @ObservationIgnored private var pointed: UUID?
    /// Nothing opens by itself until the pointer has moved, as it may already rest on a row when the window opens.
    @ObservationIgnored private var pointerMoved = false
    /// The arrow keys were used last, so Space shows the chosen row instead of typing a space.
    private(set) var isChoosing = false
    /// Copies made before the window opened can still be on their way into history.
    @ObservationIgnored private var arrivalsUntil: Date?
    /// Rows keep their place while the window is open, also when one is copied again.
    private var datesAtOpening: [UUID: Date] = [:]
    /// The reader's work when its picture was shown, and when it was last copied.
    @ObservationIgnored private var workAtShowing = 0
    @ObservationIgnored private var workAtCopying = 0

    init(reader: PanelModel, clips: ClipHistory, preferences: Preferences, pages: PDFPages = PDFPages(),
         pasteboard: NSPasteboard = .general, clock: any ReadingClock = SystemReadingClock()) {
        self.reader = reader
        self.clips = clips
        self.preferences = preferences
        self.pages = pages
        self.pasteboard = pasteboard
        self.clock = clock
        reader.opensImagesItself = false
        reader.historyChanged = { [weak self] in self?.historyChanged() }
        pages.show = { [weak self] pixels, scale, id in self?.reader.showPage(pixels, pixelsPerPoint: scale, id: id) }
    }

    // MARK: The list

    private var allItems: [ClipboardItem] {
        (reader.historyEntries.map(ClipboardItem.image) + clips.clips.map(ClipboardItem.clip)).filter { $0.id != deleted?.id }
    }

    /// Every pinned item, in the user's order.
    var pinnedItems: [ClipboardItem] {
        allItems.filter { $0.pin != nil }.sorted { ($0.pin ?? 0, $0.id.uuidString) < ($1.pin ?? 0, $1.id.uuidString) }
    }

    /// Everything else, newest first.
    var recentItems: [ClipboardItem] {
        let dates = datesAtOpening
        func date(_ item: ClipboardItem) -> Date { dates[item.id] ?? item.date }
        return allItems.filter { $0.pin == nil }.sorted {
            let a = date($0), b = date($1)
            return a == b ? $0.id.uuidString > $1.id.uuidString : a > b
        }
    }

    var isSearching: Bool { !TranscriptIndex.normalize(query).isEmpty }

    /// The pinned rows on view: at most three until the user asks for the rest.
    var visiblePins: [ClipboardItem] {
        let pins = pinnedItems
        return showsAllPins || pins.count <= Self.pinnedRows ? pins : Array(pins.prefix(Self.pinnedRows))
    }

    /// The search's results, pinned ones first.
    var results: [ClipboardItem] {
        guard isSearching else { return [] }
        _ = matchesVersion
        let images = reader.historySearch?.matches ?? []
        return (pinnedItems + recentItems).filter { item in
            switch item {
            case .image(let entry): filter != .text && images.contains(entry.id)
            case .clip(let clip): filter != .images && clipMatches.contains(clip.id)
            }
        }
    }

    /// Every row on view, from top to bottom.
    var rows: [ClipboardItem] { isSearching ? results : visiblePins + recentItems }
    var isEmpty: Bool { allItems.isEmpty }
    func item(_ id: UUID?) -> ClipboardItem? { id.flatMap { id in allItems.first { $0.id == id } } }
    /// The rows ⌘1 to ⌘9 copy: the newest nine, or the first nine results.
    var numberedRows: [UUID] { (isSearching ? results : recentItems).prefix(9).map(\.id) }

    /// The words around a match in a picture, once its text has been looked up.
    func transcript(of id: UUID) -> String? { transcripts[id] }

    private func queryChanged() {
        chosen = nil
        isChoosing = false
        reader.historySearch?.query = query
        matching?.cancel()
        let normalized = TranscriptIndex.normalize(query)
        guard !normalized.isEmpty else {
            clipMatches = []
            transcripts = [:]
            filter = .all
            matchesVersion += 1
            return
        }
        matching = Task { [weak self, clips] in
            let found = await clips.matches(normalized)
            guard !Task.isCancelled, let self else { return }
            clipMatches = found
            matchesVersion += 1
        }
    }

    /// Looks up the text of a matching picture, for its row in the results.
    func loadTranscript(of id: UUID) async {
        guard transcripts[id] == nil, let text = await reader.transcript(of: id) else { return }
        transcripts[id] = text
    }

    // MARK: Opening and closing

    func opened() {
        guard !isOpen else { return }
        isOpen = true
        datesAtOpening = Dictionary((reader.historyEntries.map { ($0.id, $0.date) } + clips.clips.map { ($0.id, $0.date) }),
                                    uniquingKeysWith: { first, _ in first })
        pointerMoved = false
        missing = []
        reader.opened()
        // Opening checks the clipboard once more, so a copy made just before counts as made before.
        arrivalsUntil = Date()
        showNewestPicture()
    }

    func closed() {
        guard isOpen else { return }
        isOpen = false
        commitDeletion()
        closePane()
        query = ""
        filter = .all
        showsAllPins = false
        chosen = nil
        isChoosing = false
        copied = nil
        feedback?.cancel()
        arrivalsUntil = nil
        datesAtOpening = [:]
        reader.dismissed()
    }

    private func historyChanged() {
        if let shown, item(shown) == nil, !isShowingPage { closePane() }
        showNewestPicture()
    }

    /// With a picture as the newest copy, the window opens with it in the reader. Not once the user has started on anything.
    private func showNewestPicture() {
        guard isOpen, let arrivalsUntil, preferences.startsWithNewestPicture, shown == nil, chosen == nil, query.isEmpty,
              case .image(let entry)? = allItems.max(by: { $0.date < $1.date }), entry.thumbnail != nil, entry.date <= arrivalsUntil
        else { return }
        show(entry.id)
    }

    // MARK: The side pane

    var pane: Pane {
        guard let item = item(shown) else { return .closed }
        return item.isImage || item.isPDF ? .reader : .text
    }

    private var isShowingPage: Bool { item(shown)?.isPDF == true }

    func show(_ id: UUID, hold: Bool = false) {
        pointing?.cancel()
        guard let item = item(id) else { return }
        if hold { isHeld = true }
        guard shown != id else { return }
        finishEditing()
        if !hold { isHeld = false }
        if isShowingPage { pages.close() }
        shown = id
        arrivalsUntil = nil
        readerHasKeyboard = false
        copied = nil
        if item.isImage || item.isPDF { keepsReaderWidth = true }
        switch item {
        case .image(let entry):
            reader.selectHistory(entry.id)
        case .clip(let clip) where item.isPDF:
            pages.open(clip.id) { [clips] in await clips.fileStates(of: clip.id).first ?? .missing }
        case .clip: break
        }
        workAtShowing = reader.workCount
        workAtCopying = reader.workCount
    }

    func closePane() {
        pointing?.cancel()
        finishEditing()
        if isShowingPage { pages.close() }
        shown = nil
        isHeld = false
        readerHasKeyboard = false
        keepsReaderWidth = false
        arrivalsUntil = nil
        if copied != nil, case .row = copied {} else { copied = nil }
    }

    /// The button in the search bar: opens the pane on the chosen row, or the last one pointed at, or the first.
    func togglePane() {
        if shown != nil { closePane() }
        else if let id = item(chosen)?.id ?? item(pointed)?.id ?? rows.first?.id { show(id, hold: true) }
    }

    /// The user selected or edited something here since the picture was shown, and hasn't copied it yet.
    var hasUncopiedWork: Bool { pane == .reader && reader.workCount > max(workAtShowing, workAtCopying) && hasReaderSelection }
    private var hasReaderSelection: Bool { reader.hasSelection || (reader.isSelectingCells && reader.canCopyTable) }
    /// Something is selected that was selected since the picture was shown, so Esc clears it first.
    private var hasFreshSelection: Bool { pane == .reader && reader.workCount > workAtShowing && hasReaderSelection }

    // MARK: Pointing

    /// The pointer moved inside the window.
    func pointerDidMove() { pointerMoved = true }

    /// The pointer is on a row, but not on one of the row's own buttons. `headingToPane` says that it is moving towards the
    /// open pane, so rows crossed on the way don't count.
    func point(at id: UUID, headingToPane: Bool = false) {
        pointing?.cancel()
        pointed = id
        guard pointerMoved, preferences.opensPaneOnHover, shown != id, !isHeld, !hasUncopiedWork, editing == nil, !isDragging,
              !headingToPane else { return }
        let delay = shown == nil ? Self.openingDelay : Self.changingDelay
        pointing = Task { [weak self, clock] in
            try? await clock.sleep(seconds: delay)
            guard !Task.isCancelled, let self, isOpen, pointed == id, !isDragging else { return }
            show(id)
        }
    }

    /// The pointer left the rows, reached a row's button or the pane, or the list scrolled.
    func stopPointing() { pointing?.cancel() }

    func listScrolled() {
        pointing?.cancel()
        pointerMoved = false
    }

    // MARK: Copying

    /// A click on a row. Pictures open in the reader. Everything else is copied, and the window closes.
    func click(_ id: UUID) {
        pointing?.cancel()
        guard let item = item(id) else { return }
        if item.isImage { show(id, hold: true) } else { copyAndClose(id) }
    }

    /// Copies an item, ticks its row and closes the window. A file that is gone stays in view and says so.
    func copyAndClose(_ id: UUID, plain: Bool = false) {
        guard let item = item(id) else { return }
        pointing?.cancel()
        Task {
            let done = switch item {
            case .image: await reader.copyPicture(id)
            case .clip: await clips.copy(id, plain: plain, to: pasteboard)
            }
            guard done else {
                if !item.isImage { missing.insert(id) }
                return
            }
            confirm(.row(id), for: Self.rowFeedback) { self.closeWindow() }
        }
    }

    /// The reader's buttons. The window stays open, and the pane follows the pointer again.
    func copySelection() {
        reader.copy(all: false)
        workAtCopying = reader.workCount
        confirm(.selection, for: Self.buttonFeedback)
    }

    func copyAllText() {
        reader.copy(all: true)
        workAtCopying = reader.workCount
        confirm(.allText, for: Self.buttonFeedback)
    }

    /// The whole picture, or the PDF's file.
    func copyShown() {
        guard let item = item(shown) else { return }
        Task {
            if item.isImage {
                if await reader.copyPicture(item.id) { confirm(.picture, for: Self.buttonFeedback) }
            } else if await clips.copy(item.id, plain: false, to: pasteboard) {
                confirm(.file, for: Self.buttonFeedback)
            } else {
                missing.insert(item.id)
            }
        }
        workAtCopying = reader.workCount
        isHeld = false
    }

    /// Copies something worked out from an item, such as a file's path or the text of a picture, and closes the window.
    func copyText(_ text: String, from id: UUID) {
        guard !text.isEmpty else { return }
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return }
        confirm(.row(id), for: Self.rowFeedback) { [weak self] in self?.closeWindow() }
    }

    private func confirm(_ what: Copied, for seconds: Double, then finish: (() -> Void)? = nil) {
        feedback?.cancel()
        copied = what
        if case .row = what {} else { isHeld = false }
        feedback = Task { [weak self, clock] in
            try? await clock.sleep(seconds: seconds)
            guard !Task.isCancelled, let self else { return }
            copied = nil
            finish?()
        }
    }

    // MARK: Keyboard

    /// Returns false for a key the window doesn't use now, which then does what it normally does.
    func press(_ key: Key) -> Bool {
        switch key {
        case .up, .down:
            let ids = rows.map(\.id)
            guard !ids.isEmpty else { return true }
            let current = chosen.flatMap(ids.firstIndex(of:))
            let next = switch (key, current) {
            case (.down, nil): 0
            case (.down, let index?): min(index + 1, ids.count - 1)
            case (_, nil): ids.count - 1
            case (_, let index?): max(index - 1, 0)
            }
            chosen = ids[next]
            isChoosing = true
            pointing?.cancel()
            if shown != nil { show(ids[next]) }
            return true
        case .enter:
            if readerHasKeyboard, hasReaderSelection {
                copySelection()
                closeSoon()
                return true
            }
            guard let target = item(chosen)?.id ?? (isSearching ? results.first?.id : item(shown)?.id) else { return false }
            if chosen == nil, target == shown, hasFreshSelection {
                copySelection()
                closeSoon()
            } else {
                copyAndClose(target)
            }
            return true
        case .space:
            guard isChoosing, let chosen else { return false }
            if shown == chosen { closePane() } else { show(chosen, hold: true) }
            return true
        case .escape:
            escape()
            return true
        case .tab:
            guard pane == .reader else { return false }
            readerHasKeyboard.toggle()
            return true
        case .number(let number):
            guard numberedRows.indices.contains(number - 1) else { return false }
            copyAndClose(numberedRows[number - 1])
            return true
        case .pin:
            guard let id = target else { return false }
            togglePin(id)
            return true
        case .delete:
            guard let id = target else { return false }
            delete(id)
            return true
        case .copy:
            if pane == .reader, readerHasKeyboard || hasFreshSelection, hasReaderSelection {
                copySelection()
                return true
            }
            guard let id = item(chosen)?.id ?? item(shown)?.id else { return false }
            copyAndClose(id)
            return true
        }
    }

    /// Typing goes to the search, so the arrow keys no longer decide what Space does.
    func typed() { isChoosing = false }

    /// The row that ⌥P and ⌥⌫ act on.
    private var target: UUID? { item(chosen)?.id ?? item(shown)?.id ?? item(pointed)?.id }

    /// One step back each time: the selection, the pane, the search, the window.
    func escape() {
        if editing != nil { cancelEditing() }
        else if hasFreshSelection { clearReaderSelection() }
        else if shown != nil { closePane() }
        else if !query.isEmpty { query = "" }
        else { closeWindow() }
    }

    func clearReaderSelection() {
        if reader.isSelectingCells { reader.toggleCellSelection() } else { reader.clearAllFragments() }
        workAtShowing = reader.workCount
    }

    private func closeSoon() {
        feedback?.cancel()
        feedback = Task { [weak self, clock] in
            try? await clock.sleep(seconds: Self.rowFeedback)
            guard !Task.isCancelled else { return }
            self?.closeWindow()
        }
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

    /// Moves a pinned item above another one, or to the end.
    func movePin(_ id: UUID, above other: UUID?) {
        let pins = pinnedItems.filter { $0.id != id }
        guard let item = item(id), item.pin != nil else { return }
        let position = other.flatMap { other in pins.firstIndex { $0.id == other } } ?? pins.count
        let before = position > 0 ? pins[position - 1].pin : nil
        let after = position < pins.count ? pins[position].pin : nil
        let rank = switch (before, after) {
        case (let before?, let after?): (before + after) / 2
        case (nil, let after?): after - 1
        case (let before?, nil): before + 1
        case (nil, nil): 0.0
        }
        setPin(rank, for: item)
        // Halving the gap again and again runs out of numbers in the end. Then every pin gets a whole number.
        if let before, let after, rank == before || rank == after {
            for (index, item) in pinnedItems.enumerated() { setPin(Double(index), for: item) }
        }
    }

    private func setPin(_ pin: Double?, for item: ClipboardItem) {
        switch item {
        case .image(let entry): Task { await reader.pinImage(entry.id, at: pin) }
        case .clip(let clip): clips.setPin(pin, for: clip.id)
        }
    }

    // MARK: Deleting

    /// Hides an item at once and removes it once Undo is no longer offered.
    func delete(_ id: UUID) {
        guard let item = item(id) else { return }
        commitDeletion()
        let order = rows.map(\.id)
        if shown == id { closePane() }
        if chosen == id {
            let index = order.firstIndex(of: id) ?? 0
            chosen = order.indices.contains(index + 1) ? order[index + 1] : index > 0 ? order[index - 1] : nil
        }
        if pointed == id { pointed = nil }
        deleted = item
        undoEnd = Task { [weak self, clock] in
            try? await clock.sleep(seconds: Self.undoTime)
            guard !Task.isCancelled else { return }
            self?.commitDeletion()
        }
    }

    func undoDelete() {
        undoEnd?.cancel()
        deleted = nil
    }

    /// Removes the hidden item for good. Closing the window and quitting do this too.
    func commitDeletion() {
        undoEnd?.cancel()
        guard let item = deleted else { return }
        switch item {
        case .image(let entry):
            // It stays hidden until the history has let go of it.
            Task {
                await reader.removeImages([entry.id])
                if deleted?.id == entry.id { deleted = nil }
            }
        case .clip(let clip):
            clips.remove([clip.id])
            deleted = nil
        }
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
        if !text.isEmpty { clips.edit(id, text: text) }
    }

    func cancelEditing() { editing = nil }
    private func finishEditing() { editing = nil }

    // MARK: Dragging out

    /// An item leaves its row. The pane closes at once, as it would cover the place to drop on.
    func dragStarted() {
        isDragging = true
        closePane()
    }

    /// After a successful drop the window closes. Otherwise it stays as it was.
    func dragEnded(dropped: Bool) {
        isDragging = false
        if dropped { closeWindow() }
    }

    // MARK: Files and links

    func openInBrowser(_ id: UUID) {
        guard let clip = item(id)?.clip, clip.kind == .link, let text = clips.text(of: id), let url = ClipKind.webAddress(text) else { return }
        if openAddress(url) { closeWindow() }
    }

    func showInFinder(_ id: UUID) {
        Task {
            let urls = await availableFiles(of: id)
            guard !urls.isEmpty else { missing.insert(id); return }
            revealFiles(urls)
            closeWindow()
        }
    }

    func openFile(_ id: UUID) {
        Task {
            let urls = await availableFiles(of: id)
            guard !urls.isEmpty else { missing.insert(id); return }
            for url in urls { _ = openAddress(url) }
            closeWindow()
        }
    }

    private func availableFiles(of id: UUID) async -> [URL] {
        await clips.fileStates(of: id).compactMap {
            switch $0 {
            case .available(let url, _), .inCloud(let url): url
            case .missing: nil
            }
        }
    }

    // MARK: Pausing

    var isPaused: Bool { !reader.automaticCollection && !reader.historyNeedsRepair && reader.historySettingsReady }

    func setPaused(_ paused: Bool) { Task { await reader.setAutomaticCollection(!paused) } }

    /// macOS doesn't let Inkpluck see what is copied.
    var isBlocked: Bool { !isPaused && !reader.backgroundAccessAllowed }
}
