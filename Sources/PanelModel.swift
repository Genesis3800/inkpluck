import AppKit
import Observation

enum ResultViewMode: String, Codable, Sendable {
    case verify, transcript

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let raw = try value.decode(String.self)
        if raw == "liveText" { self = .verify; return }
        guard let mode = Self(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown saved image view: " + raw)
        }
        self = mode
    }
}

@MainActor
@Observable
final class PanelModel {
    enum Phase {
        case idle
        /// A newly chosen picture is being decoded. The panel still shows the previous image.
        case reading
    }

    struct Result {
        let image: NSImage
        let pixels: CGImage
        /// Pixels per point at the size the picture had on screen, which the zoom calls 100%.
        var pixelsPerPoint: CGFloat = 1
        /// What Copy All copies: the document reader's text, or Live Text's while it stands in.
        var analysis: Recognition
        var fragmentMap: FragmentMap?
        var links: [ImageLink] = []
        var document: DocumentLayout?
        /// Live Text's text stands in until the document reader's result arrives.
        var usesBackup = false
        /// No text has arrived yet.
        var awaitingText = false
        /// Both readers failed.
        var readFailed = false
    }

    /// The text that Copy All copies and the transcript shows.
    struct Recognition: Sendable { let transcript: String }

    private(set) var phase: Phase = .idle
    private(set) var result: Result?
    private(set) var notice: String?
    private(set) var fragments: [SelectedFragment] = []
    private(set) var tableSelection: TableSelection?
    @ObservationIgnored private var joins: [FragmentJoin] = []
    private var clearedSelection: SavedSelection?
    private var previewBeforeJoining: PreviewSnapshot?
    private(set) var selection = ""
    private var nativePreview: String?
    private(set) var nativeRanges: [NSRange] = []
    private(set) var mode: ResultViewMode = .verify
    /// The image on display. A page of a PDF has an identifier too, although it isn't in history.
    private(set) var activeHistoryID: UUID?
    private(set) var isShowingPage = false
    /// Selections on pages. Like everything about a page they are never saved, so they last until Inkpluck quits.
    @ObservationIgnored private var pageDrafts: [UUID: SavedSelection] = [:]
    /// A change that removes images, until the user has agreed to it.
    private(set) var storageConfirmation: HistoryChangePlan?
    private(set) var settingsError: String?
    private(set) var isChangingHistory = false

    private let history: ImageHistory?
    private let pasteboard: NSPasteboard
    private let openAddress: (URL) -> Bool
    @ObservationIgnored private var panelVisible = false
    /// From an update's Install and Relaunch until Inkpluck quits, or the update fails. History doesn't change then.
    private(set) var finishingUpdate = false
    @ObservationIgnored private var draftNeedsCheckpoint = false
    @ObservationIgnored private var settingsSession = UUID()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var loadingHistoryID: UUID?
    /// The image whose reading the panel follows.
    @ObservationIgnored private var watchedID: UUID?
    /// The open image's saved selection, kept until its text arrives so its transcript ranges can be checked against it.
    @ObservationIgnored private var savedDraft: SavedSelection?
    /// Live Text's text was selected, edited or copied. The document reader's text then waits until the image is left.
    @ObservationIgnored private var backupInUse = false
    @ObservationIgnored private var documentTextAfterLeaving: TextReading?
    /// Both readers failed for this image. Clicking it again tries once more.
    @ObservationIgnored private var failedHistoryID: UUID?
    @ObservationIgnored private var tableRecovery: Task<Void, Never>?
    @ObservationIgnored private var tableRecoveryTried: Set<UUID> = []
    @ObservationIgnored private var unreadCellSearch: Task<Void, Never>?
    /// The ring beside the zoom buttons: one load, from choosing an image until dragging, links and tables are ready.
    private(set) var loadProgress: LoadProgress?
    @ObservationIgnored private var loadProgressImage: UUID?
    @ObservationIgnored private var loadProgressEnd: Task<Void, Never>?
    /// The ring of the image on display while another image loads. It comes back if that load doesn't happen.
    @ObservationIgnored private var displayedProgress: (image: UUID, progress: LoadProgress)?
    @ObservationIgnored private var savedImageRanges: [NSRange]?
    @ObservationIgnored private var confirmation: Task<Void, Never>?
    /// What quitting waits for. Quit can be asked for again, and then waits for the same.
    @ObservationIgnored private var quitWait: Task<Void, Never>?

    /// A selection that Delete or Remove took away, which ⌘Z puts back.
    private enum Removal {
        /// The pieces, each with the piece it comes before in the copy order (none at the end).
        case fragments([(before: UUID?, fragment: SelectedFragment)], join: RemovedJoin? = nil)
        case rows(Set<Int>, drags: [Int: Int])
    }
    private struct RemovedJoin {
        let join: FragmentJoin
        let spaces: [String]
    }
    /// The open image's removals, newest last.
    @ObservationIgnored private var removals: [Removal] = []

    /// Images were added, removed or changed.
    @ObservationIgnored var historyChanged: (() -> Void)?
    /// Reads a copied text or files, and receives what it read, unless the clipboard already held it when Inkpluck opened.
    /// The app connects these to the clipboard window's list.
    @ObservationIgnored var captureClip: (NSPasteboard) -> ClipCapture? = { _ in nil }
    @ObservationIgnored var onClip: (ClipCapture, CopySource?) -> Void = { _, _ in }
    /// The date of the newest text, link, colour or file. The list mixes them with the pictures by date, so a picture copied now
    /// goes above it too. The app connects this to the list as well.
    @ObservationIgnored var newestClipDate: () -> Date? = { nil }
    /// When a text, link, colour or file copied now goes in the list: at the top, also above pictures that carry later dates, as
    /// after the clock was set back. Its own store puts it above the other texts.
    var dateForNewClip: Date { HistoryStore.date(Date(), onTopOf: historyEntries.map(\.date).max()) }
    /// Where a copy made now would come from.
    @ObservationIgnored var currentSource: () -> CopySource? = { nil }
    /// Whether the app in front is one whose copies are never saved.
    @ObservationIgnored var isExcluded: () -> Bool = { false }
    /// Where the last copy noticed while Inkpluck runs is kept. The next launch saves a picture that is still on the clipboard only
    /// if it is that copy. The app keeps it in its preferences; without them it lasts as long as the process.
    @ObservationIgnored var noticedCopies: UserDefaults?
    /// Counts the user's own selections and edits, so the window can tell them from a saved selection that came back.
    private(set) var workCount = 0

    init(pasteboard: NSPasteboard = .general, historyStore: HistoryStore? = nil, readers: TextReaders = .system,
         preparation: ReaderReadiness.Steps = .system, openAddress: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.pasteboard = pasteboard
        self.openAddress = openAddress
        self.history = historyStore.map { ImageHistory(store: $0, pasteboard: pasteboard, readers: readers, preparation: preparation) }
        self.history?.onRemoval = { [weak self] in self?.discardRemovedImages($0) }
    }

    var historyEntries: [HistoryEntry] { history?.entries ?? [] }
    var historySearch: HistorySearch? { history?.search }
    var needsHistoryTrim: Bool { history?.isOverLimit ?? false }
    var historyNotice: String? {
        if let notice = history?.notice { return notice }
        if let skipped = history?.skippedFromLastCopy, skipped > 0 {
            return skipped == 1 ? "Skipped 1 image from this copy." : "Skipped \(skipped) images from this copy."
        }
        guard needsHistoryTrim else { return nil }
        // Below the largest limit, keeping more pictures saves new ones too.
        return imageLimit < HistorySettings.imageLimits.upperBound ? "Remove the oldest pictures or keep more in Settings to save new ones."
            : "Remove the oldest pictures in Settings to save new ones."
    }
    var backgroundAccessAllowed: Bool {
        history?.access == .default || history?.access == .alwaysAllow
    }

    func startHistory() {
        history?.start(captureClip: { [weak self] in self?.captureClip($0) }, onClip: { [weak self] in self?.onClip($0, $1) },
                       newestClip: { [weak self] in self?.newestClipDate() },
                       currentSource: { [weak self] in self?.currentSource() },
                       isExcluded: { [weak self] in self?.isExcluded() ?? false },
                       noticedCopies: noticedCopies) { [weak self] in self?.historyChanged?() }
    }

    func finishHistory() async { await history?.finish() }
    func prepareForUpdateRelaunch() throws {
        guard !isChangingHistory, work == nil else { throw UpdateCheckpointError.changingHistory }
        guard !isShowingPage else { return }
        guard draftNeedsCheckpoint || !fragments.isEmpty || !selection.isEmpty || tableSelection?.rows.isEmpty == false else { return }
        guard let history, let id = activeHistoryID else { return }
        try history.checkpointForUpdate(currentDraft, for: id)
        draftNeedsCheckpoint = false
    }

    func finishEditingForUpdate(_ completion: @escaping @MainActor (Swift.Result<Void, any Error>) -> Void) {
        if storageConfirmation != nil { cancelStorageChange() }
        finishingUpdate = true
        let checkpoint: @MainActor () -> Void = {
            do {
                try self.prepareForUpdateRelaunch()
                completion(.success(()))
            } catch {
                self.resumeAfterFailedUpdate()
                completion(.failure(error))
            }
        }
        if let history { history.pauseCaptureForUpdate(checkpoint) } else { checkpoint() }
    }

    func finishEditingForUpdate() async throws {
        try await withCheckedThrowingContinuation { continuation in
            finishEditingForUpdate { continuation.resume(with: $0) }
        }
    }

    func resumeAfterFailedUpdate() {
        guard finishingUpdate else { return }
        finishingUpdate = false
        history?.resumeCaptureAfterUpdate()
    }

    /// For quitting: saves no more copies, and returns what waits until the pictures copied before are saved. A picture file on a
    /// disk that has stopped answering must not keep Inkpluck from quitting, so the wait ends after ten seconds at the latest, well
    /// beyond the three that five very large pictures take. It needs no main thread, which AppKit can keep busy then.
    func stopHistoryCapture() -> Task<Void, Never>? {
        guard let writer = history?.stopCapturing() else { return nil }
        if let quitWait { return quitWait }
        // Whichever comes first ends the wait: the last picture saved, or the time up.
        let (ended, end) = AsyncStream<Void>.makeStream()
        let limit = Task { @concurrent in
            try? await Task.sleep(for: .seconds(10))
            end.finish()
        }
        Task { @concurrent in
            await writer.value
            end.finish()
            limit.cancel()
        }
        let wait = Task(name: "Wait for the pictures before quitting") { @concurrent in for await _ in ended {} }
        quitWait = wait
        return wait
    }
    func requestHistoryAccess() { history?.requestAccess() }

    var imageLimit: Int { history?.limit ?? 20 }
    var keepTime: KeepTime { history?.keepTime ?? .forever }
    /// False until the user chooses, and once 1.0.0 or a repair has dropped the choice.
    var hasKeepTime: Bool { history?.keepTime != nil }
    var storageBytes: Int64? {
        guard let history, history.isReady else { return nil }
        return history.usedBytes + history.search.storageBytes
    }
    var automaticCollection: Bool { !(history?.isPaused ?? false) && !historyNeedsRepair }
    /// When the pause ends by itself. Nil while the user has to resume.
    var pausedUntil: Date? { history?.pausedUntil }
    var pauseText: String {
        pausedUntil.map { "Paused until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Paused, not saving copies"
    }
    var historySettingsReady: Bool { history?.isReady == true }
    var historyCleanupPending: Bool { history?.cleanupPending == true }
    var historyNeedsRepair: Bool { history?.needsRepair == true }

    func repairHistory() async {
        guard let history, history.needsRepair, !isChangingHistory, !finishingUpdate else { return }
        isChangingHistory = true
        defer { isChangingHistory = false }
        settingsError = nil
        do { try await history.repair() }
        catch { settingsError = "Couldn’t repair image history. \(error.localizedDescription)" }
    }

    func setAutomaticCollection(_ enabled: Bool, pausedUntil end: Date? = nil) async {
        guard let history, history.isReady, !isChangingHistory else { return }
        isChangingHistory = true
        defer { isChangingHistory = false }
        settingsError = nil
        do { try await history.setPaused(!enabled, until: end) }
        catch {
            settingsError = "Couldn’t pause or resume saving copies. \(error.localizedDescription)"
            // Pause is chosen in the clipboard window, so the failure is told there too.
            if !enabled { history.report("Couldn’t pause saving copies. \(error.localizedDescription)", from: .pause) }
        }
    }

    func setKeepTime(_ time: KeepTime) async {
        settingsError = nil
        do { try await history?.setKeepTime(time) }
        catch { settingsError = "Couldn’t change how long items are kept. \(error.localizedDescription)" }
    }

    /// Reads the list and the settings again, as another running copy may have changed them. Returns false if it can't.
    func refreshHistory() async -> Bool { (try? await history?.refresh()) != nil }
    /// The limit for pictures saved beside them, as another running copy may have changed it. Nil if it can't be read.
    func savedImageLimit() async -> Int? { await history?.savedLimit() }

    func requestImageLimit(_ limit: Int) async {
        guard HistorySettings.imageLimits.contains(limit), let history else { return }
        await requestChange(history.plan(.limit(limit)))
    }

    func requestClearHistory() async {
        guard let history else { return }
        await requestChange(history.plan(.clear))
    }

    /// Removes the oldest picture that isn't pinned when there is exactly one too many, without asking. 2.0.0 leaves one after an
    /// unpin in a full history and would remove it at the next copy, while this version saves no new picture until the oldest
    /// goes. More than one too many still waits for the user. Returns whether the picture went.
    @discardableResult
    func removeOnePictureTooMany() async -> Bool {
        guard let history, historySettingsReady, storageConfirmation == nil, !isChangingHistory, !finishingUpdate,
              history.picturesOverLimit == 1 else { return false }
        let plan = history.plan(.limit(history.limit))
        guard plan.affectedIDs.count == 1 else { return false }
        isChangingHistory = true
        defer { isChangingHistory = false }
        // If another running copy has changed the pictures or the limit meanwhile, the plan is out of date and nothing goes.
        return (try? await history.apply(plan, keepingSavedLimit: true)) == .applied
    }

    private func requestChange(_ plan: HistoryChangePlan) async {
        guard historySettingsReady, !isChangingHistory, !finishingUpdate else { return }
        settingsError = nil
        if !plan.affectedIDs.isEmpty || plan.change == .clear {
            storageConfirmation = plan
        } else {
            await applyStorageChange(plan)
        }
    }

    func cancelStorageChange() {
        storageConfirmation = nil
        settingsSession = UUID()
    }

    /// Returns whether the pictures are now as the plan said. They aren't when the change is refused, fails or asks again.
    @discardableResult
    func confirmStorageChange() async -> Bool {
        guard let plan = storageConfirmation, !isChangingHistory, !finishingUpdate else { return false }
        storageConfirmation = nil
        return await applyStorageChange(plan)
    }

    @discardableResult
    private func applyStorageChange(_ plan: HistoryChangePlan) async -> Bool {
        guard let history else { return false }
        let session = settingsSession
        isChangingHistory = true
        defer { isChangingHistory = false }
        var proposal = plan
        do {
            while true {
                let outcome = try await history.apply(proposal)
                guard case .stale(let updated) = outcome, session == settingsSession else { return outcome == .applied }
                if !updated.affectedIDs.isEmpty {
                    storageConfirmation = updated
                    return false
                }
                // Nothing is left that it would remove.
                guard case .limit = updated.change else { return true }
                proposal = updated
            }
        } catch {
            settingsError = "Couldn’t update image history. \(error.localizedDescription)"
            return false
        }
    }

    /// Nothing shows an image that has left the history, so the reader lets go of it too.
    private func discardRemovedImages(_ removed: Set<UUID>) {
        PictureFile.removeTemporary(ifIn: removed)
        if let stashed = displayedProgress?.image, removed.contains(stashed) { displayedProgress = nil }
        if loadingHistoryID.map(removed.contains) == true { invalidateWork() }
        // A removed image's ring goes at once.
        if let shown = loadProgressImage, removed.contains(shown) {
            loadProgressEnd?.cancel()
            loadProgress = nil
            loadProgressImage = nil
        }
        guard !isShowingPage, activeHistoryID.map(removed.contains) == true else { return }
        clearEditor()
    }

    private func clearEditor() {
        stopFollowingReading()
        savedDraft = nil
        documentTextAfterLeaving = nil
        tableSelection = nil
        activeHistoryID = nil
        isShowingPage = false
        draftNeedsCheckpoint = false
        result = nil
        mode = .verify
        clearedSelection = nil
        removals.removeAll()
        clearSelection()
        clearNotice()
    }

    func selectHistory(_ id: UUID) {
        guard !finishingUpdate, let history, history.entries.contains(where: { $0.id == id }) else { return }
        // The image that is open or loading carries on. Only after a failed reading does a click try again.
        if id == loadingHistoryID { return }
        if activeHistoryID == id, result != nil, failedHistoryID != id {
            invalidateWork()
            return
        }
        loadImage(id, from: history)
    }

    func changeMode(_ mode: ResultViewMode) {
        guard mode != self.mode else { return }
        self.mode = mode
        // Image fragments keep their edits while the transcript is open.
        if mode == .verify {
            if savedImageRanges == nil {
                savedDraft = nil
                selection = ""
                nativeRanges = []
                nativePreview = nil
            } else {
                restoreImageRangesIfPossible()
            }
        }
        saveDraft()
    }

    var canCopyAll: Bool {
        guard case .idle = phase, let result else { return false }
        return !result.analysis.transcript.isEmpty
    }

    var selectionText: String {
        mode == .transcript || fragments.isEmpty ? nativePreview ?? selection : fragments.lazy.map(\.text).joined()
    }

    var hasSelection: Bool {
        (mode == .verify && !fragments.isEmpty) || !selection.isEmpty
    }

    var canEditCopyPreview: Bool {
        guard case .idle = phase, result != nil else { return false }
        return hasSelection
    }

    var canUndoClearFragments: Bool { clearedSelection?.mode == mode }

    var canCopySelection: Bool {
        guard case .idle = phase, result != nil else { return false }
        if isSelectingCells { return canCopyTable }
        if mode == .verify && !fragments.isEmpty {
            return fragments.contains { !$0.text.isEmpty }
        }
        return !(nativePreview ?? selection).isEmpty
    }

    func selectNative(_ text: String, ranges: [NSRange], image: NSImage, mode sourceMode: ResultViewMode) {
        guard result?.image === image, mode == sourceMode, case .idle = phase else { return }
        selectNative(text, ranges: ranges)
    }

    func selectNative(_ text: String, ranges: [NSRange]) {
        guard mode == .transcript, selection != text || nativeRanges != ranges else { return }
        workCount += 1
        noteBackupInUse()
        savedDraft = nil
        savedImageRanges = nil
        // Once Clear All on the image can't be undone, neither can the removals before it.
        if clearedSelection?.mode == .verify { removals.removeAll() }
        clearedSelection = nil
        nativePreview = nil
        selection = text
        nativeRanges = ranges
        saveDraft()
    }

    private func clearSelection() {
        savedDraft = nil
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        nativePreview = nil
        if mode == .verify { fragments.removeAll(); joins.removeAll() }
        saveDraft()
    }

    func clearAllFragments() {
        guard case .idle = phase, hasSelection else { return }
        clearNotice()
        clearedSelection = currentDraft
        clearSelection()
    }

    func undoClearFragments() {
        guard case .idle = phase, let clearedSelection, clearedSelection.mode == mode, let result else { return }
        workCount += 1
        clearNotice()
        if mode == .verify {
            fragments = clearedSelection.fragments
            joins = clearedSelection.joins ?? []
        }
        restoreNativeText(clearedSelection, transcript: result.analysis.transcript)
        if result.document == nil || result.usesBackup { savedDraft = clearedSelection }
        self.clearedSelection = nil
        restoreImageRangesIfPossible()
        saveDraft()
    }

    private var currentDraft: SavedSelection {
        // A backup or failed reading can leave a saved selection without a visible highlight. Keep its original
        // ranges until the document text arrives or the user changes the selection.
        let visible = joins.isEmpty ? [] : Set(fragments.map(\.id))
        let visibleDrags = joins.isEmpty ? [] : Set(fragments.compactMap(\.drag))
        let savedJoins = joins.compactMap { join -> FragmentJoin? in
            var saved = join
            saved.spaces.removeAll { !visible.contains($0.owner) }
            return saved.spaces.isEmpty && !visibleDrags.contains(join.drag) ? nil : saved
        }
        return SavedSelection(fragments: fragments, joins: savedJoins.isEmpty ? nil : savedJoins, nativeText: selection, nativeRanges: savedImageRanges ?? savedDraft?.nativeRanges ?? nativeRanges,
                              mode: mode, preservesImageText: savedImageRanges == nil ? nil : true, nativePreview: nativePreview,
                              tableSelection: tableSelection)
    }

    private func saveDraft() {
        previewBeforeJoining = nil
        guard let history, let id = activeHistoryID else { return }
        if isShowingPage {
            pageDrafts[id] = currentDraft
            return
        }
        // An empty draft can be the user's latest edit, for example after Clear All.
        draftNeedsCheckpoint = !history.save(currentDraft, for: id)
    }

    func beginTextInteraction() {
        // A restored table is still being located. The user's new text work takes priority.
        guard case .idle = phase, mode == .verify, result?.document == nil || tableRecovery != nil,
              tableSelection?.isActive == true else { return }
        tableSelection?.isActive = false
        removals.removeAll()
        saveDraft()
    }

    func commitFragment(_ span: FragmentSpan, additive: Bool) {
        guard case .idle = phase, mode == .verify, !isSelectingCells, let result, let map = result.fragmentMap else { return }
        if additive && savedImageRanges != nil {
            clearNotice()
            notice = "The saved text has no image highlight. Use Show Text, or drag without ⌘ to replace it."
            return
        }
        let drag = nextDrag
        let updated: [SelectedFragment]
        var group: [UUID] = []
        var join: FragmentJoin?
        if additive {
            guard let combined = adding(span, in: map, drag: drag) else { return }
            updated = combined.fragments
            group = combined.group
            join = combined.join
        } else {
            updated = [SelectedFragment(span, drag: drag)]
        }
        beginTextInteraction()
        workCount += 1
        clearNotice()
        // Once Clear All can't be undone, neither can the removals before it.
        if canUndoClearFragments { removals.removeAll() }
        clearedSelection = nil
        savedDraft = nil
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        nativePreview = nil
        if additive {
            // A removed selection that shares letters with this drag can't come back beside it.
            placeRemovals(from: fragments, to: updated, group: group, selecting: span.range) { map.ranges(of: $0.span).contains { $0.overlaps(span.range) } }
        } else {
            removals.removeAll()
            joins.removeAll()
        }
        if let join { joins.append(join) }
        fragments = updated
        saveDraft()
    }

    /// Keep each edited fragment intact. When a drag joins earlier fragments, place the
    /// joined group at its first gesture position; all other gestures keep their order.
    /// Also returns the joined group in its new order, empty when the drag joined nothing and went to the end.
    private func adding(_ span: FragmentSpan, in map: FragmentMap, drag: Int) -> (fragments: [SelectedFragment], group: [UUID], join: FragmentJoin?)? {
        var touched = IndexSet()
        var group: [(extent: Range<Int>, fragment: SelectedFragment)] = []
        var occupied: [(range: Range<Int>, owner: Int)] = []
        for (index, fragment) in fragments.enumerated() {
            // Restored fragments may have offsets from an older OCR result.
            let ranges = map.ranges(of: fragment.span)
            let overlaps = ranges.filter { $0.overlaps(span.range) }
            guard !overlaps.isEmpty, let first = ranges.first, let last = ranges.last else { continue }
            touched.insert(index)
            occupied.append(contentsOf: overlaps.map { (range: $0, owner: group.count) })
            group.append((first.lowerBound..<last.upperBound, fragment))
        }
        guard let anchor = touched.first else { return (fragments + [SelectedFragment(span, drag: drag)], [], nil) }

        var spacesAdded: [FragmentJoin.Space] = []
        func addGap(_ range: Range<Int>, beside owner: Int, leading: Bool) {
            if let gap = map.span(in: range) {
                group.append((range, SelectedFragment(gap, drag: drag)))
            } else if let spaces = map.whitespace(in: range) {
                // A line break, or space with no glyph box, belongs to the neighbouring
                // highlight. Remember its source range so another drag adds it only once.
                let extent = group[owner].extent
                let extended = min(extent.lowerBound, range.lowerBound)..<max(extent.upperBound, range.upperBound)
                let old = group[owner].fragment.span
                let prefix = leading ? spaces : "", suffix = leading ? "" : spaces
                group[owner].extent = extended
                group[owner].fragment.span = FragmentSpan(range: extended, text: prefix + old.text + suffix,
                                                         boxes: old.boxes, firstLine: old.firstLine)
                group[owner].fragment.text = prefix + group[owner].fragment.text + suffix
                spacesAdded.append(.init(owner: group[owner].fragment.id, leading: leading, source: spaces,
                                         previewLength: spaces.utf16.count, originalRange: old.range, joinedRange: extended))
            }
        }

        var next = span.range.lowerBound
        var previous: Int?
        for (range, owner) in occupied.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if next < range.lowerBound { addGap(next..<range.lowerBound, beside: previous ?? owner, leading: previous == nil) }
            if next < range.upperBound {
                next = range.upperBound
                previous = owner
            }
        }
        if next < span.range.upperBound, let previous { addGap(next..<span.range.upperBound, beside: previous, leading: false) }

        let ordered = group.sorted { $0.extent.lowerBound < $1.extent.lowerBound }.map(\.fragment)
        var combined = fragments
        combined.remove(atOffsets: touched)
        combined.insert(contentsOf: ordered, at: anchor)
        if spacesAdded.isEmpty && combined.elementsEqual(fragments, by: { $0.id == $1.id }) {
            // The joined pieces were already together, but a removed piece among them would have moved out.
            placeRemovals(from: fragments, to: fragments, group: ordered.map(\.id)) { _ in false }
            return nil
        }
        var join: FragmentJoin?
        if !spacesAdded.isEmpty {
            let oldOrder = fragments.map(\.id)
            let existing = Set(oldOrder)
            let joinedOrder = combined.map(\.id).filter(existing.contains)
            let moved = oldOrder.indices.filter { oldOrder[$0] != joinedOrder[$0] }
            let previousOrder = moved.first.flatMap { first in moved.last.map { Array(oldOrder[first...$0]) } }
            join = FragmentJoin(drag: drag, spaces: spacesAdded, previousOrder: previousOrder,
                                members: previousOrder == nil ? nil : ordered.map(\.id).filter(existing.contains))
        }
        return (combined, ordered.map(\.id), join)
    }

    /// A removed piece goes back where it would be had it stayed. Put every removal back in a copy of the order, newest
    /// first as ⌘Z would, drop those the drag forgets, move the pieces the drag joins there as `adding` moved them, and
    /// let each removed piece remember the next piece that will be there when ⌘Z restores it.
    private func placeRemovals(from old: [SelectedFragment], to updated: [SelectedFragment], group: [UUID],
                               selecting range: Range<Int>? = nil, forgetting forgets: (SelectedFragment) -> Bool) {
        guard !removals.isEmpty else { return }
        var order = old.map(\.id)
        for case .fragments(let pieces, _) in removals.reversed() {
            for piece in pieces {
                order.insert(piece.fragment.id, at: piece.before.flatMap { order.firstIndex(of: $0) } ?? order.endIndex)
            }
        }
        removals.removeAll { removal in
            guard case .fragments(let pieces, let join) = removal else { return true }
            if let join, let range {
                // A new drag can claim the same separator from the opposite word.
                if join.join.spaces.contains(where: { $0.range.overlaps(range) }) { return true }
                if old.contains(where: { fragment in
                    (join.join.spaces.contains { $0.owner == fragment.id } || join.join.members?.contains(fragment.id) == true)
                        && forgets(fragment)
                }) { return true }
            }
            return pieces.contains { forgets($0.fragment) }
        }
        let oldIDs = Set(old.map(\.id))
        var kept: Set<UUID> = []
        for case .fragments(let pieces, _) in removals { kept.formUnion(pieces.map(\.fragment.id)) }
        order.removeAll { !oldIDs.contains($0) && !kept.contains($0) }
        let joined = Set(group).intersection(oldIDs)
        if let anchor = order.firstIndex(where: joined.contains) {
            order.removeAll(where: joined.contains)
            order.insert(contentsOf: group, at: anchor)
        } else {
            order += updated.map(\.id).filter { !oldIDs.contains($0) }
        }
        var there = Set(updated.map(\.id))
        for index in removals.indices.reversed() {
            guard case .fragments(let pieces, let join) = removals[index] else { continue }
            removals[index] = .fragments(pieces.map { piece in
                let position = order.firstIndex(of: piece.fragment.id) ?? order.endIndex
                return (before: order[min(position + 1, order.endIndex)...].first { there.contains($0) }, fragment: piece.fragment)
            }, join: join)
            there.formUnion(pieces.map(\.fragment.id))
        }
    }

    func editCopyPreview(_ text: String, replacing range: NSRange? = nil) {
        guard case .idle = phase, hasSelection, !selectionText.utf8.elementsEqual(text.utf8) else { return }
        workCount += 1
        noteBackupInUse()
        beginTextInteraction()
        clearNotice()
        if mode == .verify && !fragments.isEmpty {
            replaceFragmentPreview(with: text, replacing: range, indices: fragments.indices)
        } else {
            nativePreview = selection.utf8.elementsEqual(text.utf8) ? nil : text
        }
        saveDraft()
    }

    // The editor's undo manager needs the contributions as well as the joined string.
    var previewParts: [String] {
        mode == .verify && !fragments.isEmpty ? fragments.map(\.text) : [selectionText]
    }

    struct PreviewSnapshot {
        let parts: [String]
        fileprivate let joins: [FragmentJoin]
    }

    var previewSnapshot: PreviewSnapshot { PreviewSnapshot(parts: previewParts, joins: joins) }
    var previewJoinDrags: [Int] { joins.map(\.drag) }

    func restorePreview(_ snapshot: PreviewSnapshot) {
        guard case .idle = phase, hasSelection else { return }
        if mode == .verify && !fragments.isEmpty {
            guard snapshot.parts.count == fragments.count, snapshot.joins.map(\.drag) == previewJoinDrags else { return }
            for index in fragments.indices { fragments[index].text = snapshot.parts[index] }
            joins = snapshot.joins
            clearNotice()
            saveDraft()
        } else if let text = snapshot.parts.first {
            editCopyPreview(text)
        }
    }

    var canUndoJoinedLines: Bool { previewBeforeJoining != nil && canEditCopyPreview }

    private var joinedPreviewParts: [String]? {
        guard canEditCopyPreview, !isSelectingCells, let document = result?.document else { return nil }
        let formatting = document.formatting
        if mode == .verify && !fragments.isEmpty {
            var changed = false
            let parts = fragments.map { fragment in
                guard let formatted = formatting.formatted(source: fragment.span.text, preview: fragment.text,
                                                           boxes: fragment.span.boxes) else { return fragment.text }
                changed = true
                return formatted
            }
            return changed ? parts : nil
        }
        guard nativeRanges.count == 1,
              let formatted = formatting.formatted(source: selection, preview: selectionText) else { return nil }
        return [formatted]
    }

    var canJoinWrappedLines: Bool { joinedPreviewParts != nil }

    func joinWrappedLines() {
        guard let parts = joinedPreviewParts else { return }
        workCount += 1
        let previous = previewSnapshot
        restorePreviewParts(parts)
        previewBeforeJoining = previous
    }

    func undoJoinedLines() {
        guard canUndoJoinedLines, let previous = previewBeforeJoining else { return }
        workCount += 1
        restorePreview(previous)
    }

    private func restorePreviewParts(_ parts: [String]) {
        guard case .idle = phase, hasSelection else { return }
        if mode == .verify && !fragments.isEmpty {
            guard parts.count == fragments.count else { return }
            for index in fragments.indices where !parts[index].utf8.elementsEqual(fragments[index].text.utf8) {
                replaceFragmentPreview(with: parts[index], indices: index..<(index + 1))
            }
            clearNotice()
            saveDraft()
        } else if let text = parts.first {
            editCopyPreview(text)
        }
    }

    /// Project both highlight and separator boundaries through the same edit. If someone edits
    /// the separator itself, Delete takes that edit with its drag and Undo puts it back.
    private func replaceFragmentPreview(with text: String, replacing range: NSRange? = nil, indices: Range<Int>) {
        if joins.isEmpty {
            var parts = indices.map { fragments[$0].text }
            parts.replacePreview(with: text, replacing: range)
            for (index, part) in zip(indices, parts) { fragments[index].text = part }
            return
        }
        typealias Edge = (join: Int, space: Int)
        var edges: [UUID: [Edge]] = [:]
        for j in joins.indices {
            for s in joins[j].spaces.indices { edges[joins[j].spaces[s].owner, default: []].append((j, s)) }
        }
        var parts: [String] = []
        var slots: [Range<Int>] = []
        var edgeParts: [(Edge, Int)] = []
        for index in indices {
            let fragment = fragments[index]
            let original = fragment.text as NSString
            let attached = edges[fragment.id] ?? []
            let leading = attached.filter { joins[$0.join].spaces[$0.space].leading }.reversed()
            let trailing = attached.filter { !joins[$0.join].spaces[$0.space].leading }
            let start = parts.count
            var offset = 0
            func append(_ edge: Edge) {
                let length = min(max(0, joins[edge.join].spaces[edge.space].previewLength), original.length - offset)
                edgeParts.append((edge, parts.count))
                parts.append(original.substring(with: NSRange(location: offset, length: length)))
                offset += length
            }
            for edge in leading { append(edge) }
            var end = original.length
            for edge in trailing {
                end -= min(max(0, joins[edge.join].spaces[edge.space].previewLength), end - offset)
            }
            parts.append(original.substring(with: NSRange(location: offset, length: end - offset)))
            offset = end
            for edge in trailing { append(edge) }
            slots.append(start..<parts.count)
        }
        parts.replacePreview(with: text, replacing: range)
        for (index, slot) in zip(indices, slots) { fragments[index].text = parts[slot].joined() }
        for (edge, part) in edgeParts { joins[edge.join].spaces[edge.space].previewLength = parts[part].utf16.count }
    }

    func removeFragment(_ id: UUID) {
        removeFragments([id])
    }

    /// Delete removes the newest selection: every piece of the latest drag, or the latest block of cells. Pieces saved
    /// without a drag number count as older and go one at a time from the end.
    @discardableResult
    func removeNewestSelection() -> Bool {
        guard case .idle = phase, mode == .verify else { return false }
        if isSelectingCells {
            guard let selection = tableSelection, let table = selectedTable else { return false }
            let drags = selection.rowDrags ?? [:]
            // A damaged file can hold rows that the table doesn't have.
            let selected = selection.rows.filter(table.rows.indices.contains)
            guard let newest = selected.map({ drags[$0] ?? 0 }).max() else { return false }
            var rows = selected.filter { (drags[$0] ?? 0) == newest }
            if newest == 0, let last = IndexSet(rows).rangeView.last { rows = Set(last) }
            return removeRows(rows)
        }
        let ids: Set<UUID>
        let visible = joins.isEmpty ? [] : Set(fragments.map(\.id))
        let pieceDrag = fragments.compactMap(\.drag).max()
        let latestJoin = joins.last { $0.drag == pieceDrag || $0.spaces.contains { visible.contains($0.owner) } }
        if let newest = [pieceDrag, latestJoin?.drag].compactMap({ $0 }).max() {
            ids = Set(fragments.filter { $0.drag == newest }.map(\.id))
            if let latestJoin, latestJoin.drag == newest {
                var restoredSpaces: [String] = []
                for space in latestJoin.spaces.reversed() {
                    restoredSpaces.append(removeJoinedSpace(space))
                }
                joins.removeAll { $0.drag == newest }
                let removed = RemovedJoin(join: latestJoin, spaces: restoredSpaces.reversed())
                return removeFragments(ids, join: removed)
            }
        } else {
            ids = Set(fragments.suffix(1).map(\.id))
        }
        return removeFragments(ids)
    }

    @discardableResult
    private func removeFragments(_ ids: Set<UUID>, join: RemovedJoin? = nil) -> Bool {
        let removed = fragments.indices.filter { ids.contains(fragments[$0].id) }.map { index in
            (before: fragments[(index + 1)...].first { !ids.contains($0.id) }?.id, fragment: fragments[index])
        }
        guard !removed.isEmpty || join != nil else { return false }
        removals.append(.fragments(removed, join: join))
        fragments.removeAll { ids.contains($0.id) }
        if let join { undoJoinOrder(join.join) }
        saveDraft()
        return true
    }

    /// Put the joined members back in their old slots. Intervening highlights may have been
    /// joined separately since then: preserve those highlights' current relative order.
    private func undoJoinOrder(_ join: FragmentJoin) {
        guard let previous = join.previousOrder, let members = join.members else { return }
        let affected = Set(previous), joined = Set(members)
        let slots = fragments.indices.filter { affected.contains(fragments[$0].id) }
        let current = slots.map { fragments[$0] }
        let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var other = current.filter { !joined.contains($0.id) }.makeIterator()
        let ordered = previous.compactMap { id -> SelectedFragment? in
            guard let fragment = byID[id] else { return nil }
            return joined.contains(id) ? fragment : other.next()
        }
        guard ordered.count == slots.count else { return }
        for (slot, fragment) in zip(slots, ordered) { fragments[slot] = fragment }
    }

    /// Repeat only this gesture's move. A later gesture can have rearranged the other highlights.
    private func redoJoinOrder(_ join: FragmentJoin) {
        guard let members = join.members else { return }
        let joined = Set(members)
        guard let anchor = fragments.firstIndex(where: { joined.contains($0.id) }) else { return }
        let byID = Dictionary(fragments.filter { joined.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        fragments.removeAll { joined.contains($0.id) }
        fragments.insert(contentsOf: members.compactMap { byID[$0] }, at: anchor)
    }

    private func removeJoinedSpace(_ space: FragmentJoin.Space) -> String {
        guard let index = fragments.firstIndex(where: { $0.id == space.owner }) else { return "" }
        let old = fragments[index].span
        let source = space.leading ? old.text.dropFirst(space.source.count) : old.text.dropLast(space.source.count)
        fragments[index].span = FragmentSpan(range: space.originalRange, text: String(source), boxes: old.boxes, firstLine: old.firstLine)
        let text = fragments[index].text as NSString
        let length = min(max(0, space.previewLength), text.length)
        let divider = space.leading ? length : text.length - length
        fragments[index].text = space.leading ? text.substring(from: divider) : text.substring(to: divider)
        return space.leading ? text.substring(to: divider) : text.substring(from: divider)
    }

    /// ⌘Z puts back the last removed selection with its edits, its place in the copy order and its drag number.
    @discardableResult
    func restoreRemovedSelection() -> Bool {
        guard case .idle = phase, mode == .verify, let removal = removals.last else { return false }
        switch removal {
        case .fragments(let pieces, let removedJoin):
            // Undoing Clear All or Join Wrapped Lines comes first: they are newer than any removal.
            guard !isSelectingCells, !(canUndoClearFragments && !hasSelection), !canUndoJoinedLines else { return false }
            if let removedJoin {
                redoJoinOrder(removedJoin.join)
                for (space, text) in zip(removedJoin.join.spaces, removedJoin.spaces) {
                    guard let index = fragments.firstIndex(where: { $0.id == space.owner }) else { continue }
                    let old = fragments[index].span
                    fragments[index].span = FragmentSpan(range: space.joinedRange,
                        text: space.leading ? space.source + old.text : old.text + space.source,
                        boxes: old.boxes, firstLine: old.firstLine)
                    fragments[index].text = space.leading ? text + fragments[index].text : fragments[index].text + text
                }
                joins.append(removedJoin.join)
                joins.sort { $0.drag < $1.drag }
            }
            for piece in pieces {
                fragments.insert(piece.fragment, at: piece.before.flatMap { id in fragments.firstIndex { $0.id == id } } ?? fragments.endIndex)
            }
        case .rows(let rows, let drags):
            guard isSelectingCells, var selection = tableSelection else { return false }
            selection.rows.formUnion(rows)
            if !drags.isEmpty { selection.rowDrags = (selection.rowDrags ?? [:]).merging(drags) { $1 } }
            tableSelection = selection
        }
        removals.removeLast()
        saveDraft()
        return true
    }

    /// One more than any drag number on this image, including those of removed selections that ⌘Z can bring back.
    private var nextDrag: Int {
        var numbers = joins.map(\.drag) + fragments.compactMap(\.drag) + (tableSelection?.rowDrags.map { Array($0.values) } ?? [])
        for removal in removals {
            switch removal {
            case .fragments(let pieces, let join):
                numbers += pieces.compactMap(\.fragment.drag)
                if let join { numbers.append(join.join.drag) }
            case .rows(_, let drags): numbers += drags.values
            }
        }
        // A damaged file can hold the largest number there is, and one more would stop the app.
        return min(numbers.max() ?? 0, .max - 1) + 1
    }

    func reportUnmappedAddition() {
        // While the ring runs the letters aren't located yet, so there is nothing to report.
        guard !isPreparingImage else { return }
        clearNotice()
        notice = "Couldn’t locate letters there. Your earlier selections are still available."
    }

    func reportUnlocatedText() {
        guard !isPreparingImage else { return }
        clearNotice()
        notice = "Part of that text couldn’t be located. Use Show Text."
    }

    func opened() {
        panelVisible = true
        startHistory()
        history?.checkClipboard()
    }

    func dismissed() {
        panelVisible = false
        // Loading and reading carry on while the panel is closed.
        clearNotice()
        history?.dismissReport()
        applyDocumentTextAfterLeaving()
        // Closing the panel ends the wait. A document result that arrives while it is closed replaces Live Text's text.
        backupInUse = false
        closePages()
    }

    private func invalidateWork() {
        work?.cancel()
        work = nil
        if let cancelled = loadingHistoryID {
            // The panel stays on the image it shows.
            endProgress(ofCancelledLoad: cancelled)
            if case .reading = phase { phase = .idle }
        }
        loadingHistoryID = nil
        historySearch?.prioritizeEditor(false)
    }


    private func clearNotice() {
        confirmation?.cancel()
        confirmation = nil
        notice = nil
    }

    private static let unreadable = "Couldn’t read the text in this image."

    private func loadImage(_ id: UUID, from history: ImageHistory) {
        invalidateWork()
        clearNotice()
        phase = .reading
        loadingHistoryID = id
        startProgress(for: id, estimate: history.readingEstimate(for: id))
        // A document reading of this image that search has started is shared. Live Text's backup isn't.
        historySearch?.prioritizeEditor(true, opening: history.readings.readiness.isReady ? id : nil)
        work = Task(name: "Open image") { [weak self] in
            guard !Task.isCancelled, let self else { return }
            defer {
                // A replacement import owns the panel as soon as this task is cancelled.
                if !Task.isCancelled {
                    work = nil
                    loadingHistoryID = nil
                    historySearch?.prioritizeEditor(false)
                }
            }
            do {
                let pixels = try await history.image(for: id)
                let pixelsPerPoint = await history.pixelsPerPoint(for: id)
                let saved = await history.readings.saved(id, opening: pixels)
                try Task.checkCancellation()
                switchTo(id, pixels: pixels, pixelsPerPoint: pixelsPerPoint, saved: saved, from: history)
            } catch {
                guard !Task.isCancelled else { return }
                // The picture can't be opened. The panel stays on the previous image.
                if case .reading = phase { phase = .idle }
                endProgress(ofCancelledLoad: id)
                notice = (error as? LocalizedError)?.errorDescription ?? Self.unreadable
            }
        }
    }

    /// Switches the panel to a decoded image and its saved work in one step. Its text comes from the saved reading at once,
    /// or later from the document reader or, while that isn't ready, Live Text.
    private func switchTo(_ id: UUID, isPage: Bool = false, pixels: CGImage, pixelsPerPoint: Double, saved: TextReading?,
                          from history: ImageHistory) {
        stopFollowingReading()
        // The previous image's reading carries on in the background, without a ring.
        displayedProgress = nil
        let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
        let draft = isPage ? pageDrafts[id] ?? SavedSelection() : history.draft(for: id)
        clearedSelection = nil
        removals.removeAll()
        previewBeforeJoining = nil
        backupInUse = false
        documentTextAfterLeaving = nil
        failedHistoryID = nil
        // The image being left can fail while this one decodes. Its message doesn't belong here.
        if notice == Self.unreadable { clearNotice() }
        mode = draft.mode
        fragments = draft.fragments
        joins = draft.joins ?? []
        tableSelection = draft.tableSelection
        restoreNativeText(draft, transcript: "")
        savedDraft = draft
        activeHistoryID = id
        isShowingPage = isPage
        draftNeedsCheckpoint = false
        result = Result(image: image, pixels: pixels, pixelsPerPoint: CGFloat(pixelsPerPoint), analysis: Recognition(transcript: ""),
                        awaitingText: true)
        phase = .idle
        if let saved {
            applyDocument(saved, for: id)
        } else {
            watchedID = id
            history.readings.watch(id, pixels: pixels, isPage: isPage) { [weak self] update in self?.receive(update, for: id) }
        }
    }

    private func receive(_ update: ImageReadings.Update, for id: UUID) {
        guard activeHistoryID == id, watchedID == id, result != nil else { return }
        switch update {
        case .backup(let text, let final):
            if result?.awaitingText == true || (result?.usesBackup == true && result?.analysis.transcript != text) {
                result?.analysis = Recognition(transcript: text)
                result?.usesBackup = true
                result?.awaitingText = false
                textArrived(text)
                historySearch?.supplyText(text, for: id)
            }
            // No document reading is coming for now, so the ring ends. A late one still turns on dragging.
            if final { finishProgress(for: id) }
        case .document(let reading):
            applyDocument(reading, for: id)
        case .failed:
            finishProgress(for: id)
            guard result?.awaitingText == true else { return }
            result?.awaitingText = false
            result?.readFailed = true
            failedHistoryID = id
            notice = Self.unreadable
        }
    }

    /// The document reader's result turns on dragging, links and tables. Its text replaces Live Text's, unless that is in use.
    private func applyDocument(_ reading: TextReading, for id: UUID) {
        guard activeHistoryID == id, var current = result else { return }
        // Never change text under someone's hands. Their transcript or edits keep Live Text's text until they leave the image
        // or close the panel.
        let keepsBackupText = panelVisible && current.usesBackup && (backupInUse || mode == .transcript)
        let map = FragmentMap(reading)
        current.fragmentMap = map.isEmpty ? nil : map
        current.links = reading.links
        current.document = DocumentLayout(reading)
        current.awaitingText = false
        current.readFailed = false
        if keepsBackupText {
            documentTextAfterLeaving = reading
        } else {
            current.analysis = Recognition(transcript: reading.text)
            current.usesBackup = false
        }
        result = current
        if failedHistoryID == id {
            failedHistoryID = nil
            if notice == Self.unreadable { clearNotice() }
        }
        finishProgress(for: id)
        if !keepsBackupText { textArrived(reading.text) }
        if restoreImageRangesIfPossible() { saveDraft() }
        stopFollowingReading(keepingTableRecovery: true)
        recoverTables(of: reading, for: id)
        findUnreadCells(of: reading, for: id)
    }

    /// Checks the saved transcript selection against the text that arrived, as loading does.
    private func textArrived(_ transcript: String) {
        guard let draft = savedDraft else { return }
        nativeRanges = draft.trustedRanges(in: transcript)
        // A selection saved while the image was shown belongs to the image, even if the transcript was opened meanwhile.
        let savedImageText = draft.preservesImageText == true || draft.mode == .verify
        savedImageRanges = savedImageText && fragments.isEmpty && !selection.isEmpty ? draft.nativeRanges : nil
        if result?.usesBackup == false { savedDraft = nil }
    }

    /// Whether the ring is still waiting for the image to become ready.
    var isPreparingImage: Bool { loadProgress != nil && loadProgress?.finished == nil }

    /// The panel shows the transcript, also while its text is still on its way.
    var showsTranscript: Bool {
        guard mode == .transcript, let result else { return false }
        return result.awaitingText || !result.analysis.transcript.isEmpty
    }

    /// Every load starts a new ring from empty, with its own times.
    private func startProgress(for id: UUID, estimate: Double) {
        loadProgressEnd?.cancel()
        loadProgressEnd = nil
        // The image on display may still be preparing. Its ring comes back if this load doesn't happen.
        if let shown = loadProgressImage, shown == activeHistoryID, let progress = loadProgress, progress.finished == nil {
            displayedProgress = (shown, progress)
        }
        loadProgressImage = id
        loadProgress = LoadProgress(started: Date().timeIntervalSinceReferenceDate, estimate: estimate)
    }

    /// The image is ready, or nothing more is coming. The ring closes, stays at least its shortest time, and fades out.
    private func finishProgress(for id: UUID) {
        if displayedProgress?.image == id { displayedProgress = nil }
        guard loadProgressImage == id, var progress = loadProgress, progress.finished == nil else { return }
        progress.finished = Date().timeIntervalSinceReferenceDate
        loadProgress = progress
        let token = progress.id
        let remaining = (progress.ends ?? 0) - Date().timeIntervalSinceReferenceDate
        loadProgressEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, remaining)))
            guard !Task.isCancelled, let self, loadProgress?.id == token else { return }
            loadProgress = nil
            loadProgressImage = nil
        }
    }

    /// A load ended without changing images. If the image on display is still being prepared, its own ring comes back and
    /// carries on. Otherwise the ring of the load ends.
    private func endProgress(ofCancelledLoad id: UUID) {
        if let stashed = displayedProgress, stashed.image == activeHistoryID, loadProgressImage == id {
            displayedProgress = nil
            loadProgressEnd?.cancel()
            loadProgressEnd = nil
            loadProgressImage = stashed.image
            loadProgress = stashed.progress
        } else {
            finishProgress(for: id)
        }
    }

    private func noteBackupInUse() {
        if result?.usesBackup == true { backupInUse = true }
    }

    /// Leaving the image or closing the panel ends the wait: the document reader's text replaces Live Text's.
    private func applyDocumentTextAfterLeaving() {
        guard let reading = documentTextAfterLeaving, var current = result else { return }
        documentTextAfterLeaving = nil
        backupInUse = false
        let draft = currentDraft
        current.analysis = Recognition(transcript: reading.text)
        current.usesBackup = false
        result = current
        // Check the transcript selection against the new text, as loading does. The saved draft keeps its ranges until the
        // user changes it, so build 28, which reads Live Text's text, still finds them.
        nativeRanges = draft.trustedRanges(in: reading.text)
        savedDraft = nil
        if restoreImageRangesIfPossible() { saveDraft() }
    }

    private func stopFollowingReading(keepingTableRecovery: Bool = false) {
        if let watchedID { history?.readings.stopWatching(watchedID) }
        watchedID = nil
        if !keepingTableRecovery {
            tableRecovery?.cancel()
            tableRecovery = nil
        }
    }

    /// A table's identity comes from its text and place, so the tuned reader may not find the table that saved cells refer
    /// to. Read the image once more exactly as build 28 did. If that finds the table, keep it under its saved identity in
    /// place of the new one there, so the selection and edits fit unchanged, also in build 28. Otherwise leave them untouched.
    private func recoverTables(of reading: TextReading, for id: UUID) {
        tableRecovery?.cancel()
        tableRecovery = nil
        guard !isShowingPage, !tableRecoveryTried.contains(id), let selection = tableSelection, let history, let pixels = result?.pixels else { return }
        let missing = selection.referencedTableIDs.subtracting(reading.tables.map(\.id))
        guard !missing.isEmpty else { return }
        tableRecovery = Task(name: "Find saved tables") { [weak self] in
            let earlier = try? await ReadingTurns.shared.run { try await DocumentLayout.tablesAsInBuild28(in: pixels) }
            guard !Task.isCancelled, let self else { return }
            // Once per image and launch: a table that build 28's reading doesn't find either won't turn up on the next open.
            tableRecoveryTried.insert(id)
            let found = (earlier ?? []).filter { missing.contains($0.id) }
            guard !found.isEmpty, activeHistoryID == id else {
                tableRecovery = nil
                return
            }
            var updated = reading
            for table in found {
                func shared(_ index: Int) -> CGFloat {
                    let both = updated.tables[index].bounds.intersection(table.bounds)
                    return both.isNull ? 0 : both.width * both.height
                }
                let place = updated.tables.indices.max { shared($0) < shared($1) }
                if let place, shared(place) > 0 { updated.tables[place] = table }
                else { updated.tables.append(table) }
            }
            let stillCurrent = await history.readings.saveRecoveredTables(updated.tables, replacing: reading.tables, for: id)
            if !stillCurrent { tableRecoveryTried.remove(id) }
            guard !Task.isCancelled, activeHistoryID == id else { return }
            result?.document = DocumentLayout(updated)
            tableRecovery = nil
            findUnreadCells(of: updated, for: id)
        }
    }

    /// The reader can leave a cell empty although the picture shows something there, such as a 0 that stands alone. Such a
    /// cell is marked as not read, so that its text can be typed. Worked out each time a reading is shown, and never saved.
    private func findUnreadCells(of reading: TextReading, for id: UUID) {
        unreadCellSearch?.cancel()
        unreadCellSearch = nil
        guard !reading.tables.isEmpty, let pixels = result?.pixels else { return }
        unreadCellSearch = Task(name: "Find unread cells") { [weak self] in
            let found = await DocumentLayout.unreadCells(of: reading, in: pixels)
            // The marks belong to the tables they were found in.
            guard !Task.isCancelled, let self, activeHistoryID == id, result?.pixels === pixels,
                  result?.document?.tables == reading.tables else { return }
            unreadCellSearch = nil
            if !found.isEmpty { result?.document?.unreadCells = found }
        }
    }

    @discardableResult
    private func restoreImageRangesIfPossible() -> Bool {
        guard mode == .verify, let savedImageRanges, !savedImageRanges.isEmpty,
              nativeRanges.count == savedImageRanges.count, let result, let map = result.fragmentMap,
              let spans = map.restoredSpans(for: nativeRanges, in: result.analysis.transcript) else { return false }
        // Keep the text exactly as it was selected in the transcript, where wrapped lines may already be joined.
        let transcript = result.analysis.transcript
        fragments = zip(spans, nativeRanges).map { span, range in
            var fragment = SelectedFragment(span)
            if let selected = Range(range, in: transcript) { fragment.text = String(transcript[selected]) }
            return fragment
        }
        if let nativePreview { replaceFragmentPreview(with: nativePreview, indices: fragments.indices) }
        removals.removeAll()
        savedDraft = nil
        nativePreview = nil
        selection = ""
        nativeRanges = []
        self.savedImageRanges = nil
        return true
    }

    private func restoreNativeText(_ draft: SavedSelection, transcript: String) {
        selection = draft.nativeText
        nativeRanges = draft.trustedRanges(in: transcript)
        nativePreview = selection.isEmpty ? nil : draft.nativePreview
        let savedImageText = draft.preservesImageText == true || mode == .verify
        savedImageRanges = savedImageText && fragments.isEmpty && !selection.isEmpty ? draft.nativeRanges : nil
    }

    @discardableResult
    func copy(all: Bool) -> Bool {
        guard case .idle = phase, let result else { return false }
        if !all && isSelectingCells { return copyTable() }
        noteBackupInUse()
        let string = all ? result.analysis.transcript : selectionText
        return writeToPasteboard(string, confirmation: all ? "Copied all text." : "Copied selection.")
    }

    /// Part of the text in the copy box, which without a selection holds all of the picture's text.
    func copyPreviewText(_ string: String) {
        guard case .idle = phase, result != nil else { return }
        noteBackupInUse()
        writeToPasteboard(string, confirmation: "Copied.")
    }

    /// Links have buttons on the image, except while its cells are being selected.
    var links: [ImageLink] { isSelectingCells ? [] : result?.links ?? [] }

    func copyLink(_ link: ImageLink) -> Bool {
        guard case .idle = phase else { return false }
        return writeToPasteboard(link.url.absoluteString, confirmation: "Copied link.")
    }

    func openLink(_ link: ImageLink) -> Bool {
        guard case .idle = phase else { return false }
        clearNotice()
        // Only a web page opens, never another app or a file, even if a damaged saved reading holds another address.
        let opened = ImageLinks.isWebAddress(link.url) && openAddress(link.url)
        if !opened { notice = "Couldn’t open the link. Copy it instead." }
        return opened
    }

    /// Writes `string` as plain text, and `tabular` too as tabular text if there is one.
    @discardableResult
    private func writeToPasteboard(_ string: String, confirmation message: String, tabular: String? = nil) -> Bool {
        guard !string.isEmpty || tabular != nil else { return false }
        clearNotice()
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        if let tabular { item.setString(tabular, forType: .tabularText) }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            notice = "Couldn’t write to the clipboard. Try copying again."
            return false
        }
        notice = message
        confirmation = Task(name: "Clear copy confirmation") { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
        return true
    }
}

// What the clipboard window needs from the image history and the reader.
extension PanelModel {
    /// Puts the saved picture itself on the clipboard. Its row doesn't appear twice, and moves to the top.
    func copyPicture(_ id: UUID) async -> Bool {
        guard let history else { return false }
        do {
            return try await history.copyPicture(id)
        } catch {
            history.report("Couldn’t copy this picture. \(error.localizedDescription)")
            return false
        }
    }

    func savePicture(_ id: UUID, to url: URL) async throws { try await history?.savePicture(id, to: url) }

    /// The text of an image from its saved reading or, until it has one, as the search keeps it: in lower case and on one line.
    func transcript(of id: UUID) async -> String? { await history?.transcript(of: id) }
    func savedText(of id: UUID) async -> String? { await history?.savedText(of: id) }

    func pinImage(_ id: UUID, at pin: Double?) async {
        do { try await history?.setPin(pin, for: id) }
        catch { history?.report("Couldn’t \(pin == nil ? "unpin" : "pin") this picture. \(error.localizedDescription)") }
    }

    /// Removes images without asking. A removal that has started also happens if Inkpluck quits right after.
    func removeImages(_ ids: Set<UUID>) async {
        guard let history else { return }
        var remaining = ids
        do {
            while !remaining.isEmpty {
                guard try await history.apply(history.plan(.remove(remaining))) == .targetsMissing else { return }
                // Another running copy removed some of them.
                remaining.formIntersection(historyEntries.map(\.id))
            }
        } catch {
            history.report("Couldn’t delete from history. \(error.localizedDescription)")
        }
    }

    /// Removes the images that aren't pinned and were last copied before `cutoff`, as the index has them. The list tells whether
    /// there is anything to remove. What it shows as pinned stays too, and so do the images in `pinned`.
    func removeOldImages(before cutoff: Date, keeping pinned: Set<UUID>) async {
        guard let history, historyEntries.contains(where: { $0.pin == nil && $0.date < cutoff }) else { return }
        // 1.0.0 drops every pin in the index when it saves something. It may do that while this copy still saves a new picture.
        let kept = pinned.union(historyEntries.filter { $0.pin != nil }.map(\.id))
        do { _ = try await history.apply(history.plan(.expire(before: cutoff, keeping: kept))) }
        catch { history.report("Couldn’t delete from history. \(error.localizedDescription)") }
    }

    func checkClipboard() { history?.checkClipboard() }

    /// Shows a page of a PDF, which isn't in history. Its selections last until Inkpluck quits.
    func showPage(_ pixels: CGImage, pixelsPerPoint: CGFloat, id: UUID) {
        guard !finishingUpdate, let history else { return }
        invalidateWork()
        clearNotice()
        // The same estimate as for a picture in history.
        let megapixels = Double(pixels.width * pixels.height) / 1_000_000
        startProgress(for: id, estimate: history.readings.hasReadPage(id) ? 0.1 : min(3, 0.2 + megapixels * 0.08))
        switchTo(id, isPage: true, pixels: pixels, pixelsPerPoint: pixelsPerPoint, saved: nil, from: history)
    }

    /// The PDF was closed. Its picture and readings leave memory.
    func closePages() {
        history?.readings.forgetPages()
        guard isShowingPage, let activeHistoryID else { return }
        finishProgress(for: activeHistoryID)
        clearEditor()
    }
}

extension PanelModel {
    var tables: [DocumentTable] { result?.document?.tables ?? [] }
    var selectedTable: DocumentTable? { tables.first { $0.id == tableSelection?.tableID } }
    var isSelectingCells: Bool { mode == .verify && tableSelection?.isActive == true && selectedTable != nil }
    var includesTableHeaders: Bool { tableSelection?.includesHeaders ?? false }
    var previewRowIndices: [Int] {
        guard let selectedTable else { return [] }
        return tableSelection?.previewRows(in: selectedTable) ?? []
    }
    var selectedColumnRange: ClosedRange<Int>? {
        guard let selectedTable else { return nil }
        return tableSelection?.selectedColumns(in: selectedTable)
    }
    var previewColumnIndices: [Int] { selectedColumnRange.map(Array.init) ?? [] }
    var canCopyTable: Bool {
        guard case .idle = phase, isSelectingCells else { return false }
        return !previewRowIndices.isEmpty
    }

    func toggleCellSelection() {
        guard case .idle = phase, mode == .verify, let first = tables.first else { return }
        workCount += 1
        clearNotice()
        if selectedTable == nil {
            tableSelection = tableSelection?.selectingTable(first.id) ?? TableSelection(tableID: first.id)
        } else {
            tableSelection?.isActive.toggle()
        }
        removals.removeAll()
        saveDraft()
    }

    /// A drag in the clipboard window's reader decides by itself between words and cells. The cells stay behind the Table
    /// switch, so a piece added with ⌘ starts anew when it changes between the two.
    func selectWords(_ span: FragmentSpan, additive: Bool) {
        let leavesCells = isSelectingCells
        if leavesCells { toggleCellSelection() }
        commitFragment(span, additive: additive && !leavesCells)
    }

    func selectCells(tableID: String, rows: ClosedRange<Int>, columns: ClosedRange<Int>, additive: Bool) {
        let leavesWords = !isSelectingCells
        if leavesWords { toggleCellSelection() }
        commitCells(tableID: tableID, rows: rows, columns: columns, additive: additive && !leavesWords)
    }

    /// Chosen by hand, Table brings back the cells selected before, or else selects the whole table.
    func selectTable() {
        // A table without rows or columns has no cells to select.
        guard let chosen = selectedTable ?? tables.first, !chosen.rowBounds.isEmpty, !chosen.columnBounds.isEmpty else { return }
        if !isSelectingCells { toggleCellSelection() }
        guard let table = selectedTable, previewRowIndices.isEmpty else { return }
        commitCells(tableID: table.id, rows: 0...(table.rowBounds.count - 1), columns: 0...(table.columnBounds.count - 1), additive: false)
    }

    func commitCells(tableID: String, rows: ClosedRange<Int>, columns: ClosedRange<Int>, additive: Bool) {
        guard case .idle = phase, isSelectingCells, let current = tableSelection,
              let table = tables.first(where: { $0.id == tableID }),
              table.contains(rows: rows, columns: columns) else { return }
        if additive, !current.rows.isEmpty {
            guard current.tableID == tableID, selectedColumnRange == columns else {
                clearNotice()
                notice = "To add cells, drag across the same columns in the same table."
                return
            }
        }
        var next = current.selectingTable(tableID)
        next.columns = columns
        let drag = nextDrag
        if additive {
            let added = Set(rows).subtracting(next.rows)
            next.rows.formUnion(rows)
            if !added.isEmpty { next.rowDrags = (next.rowDrags ?? [:]).merging(added.map { ($0, drag) }) { $1 } }
        } else {
            next.rows = Set(rows)
            next.rowDrags = Dictionary(uniqueKeysWithValues: rows.map { ($0, drag) })
        }
        workCount += 1
        forgetRemovals(overlapping: rows, replacingAll: !additive || current.tableID != tableID || current.columns != columns)
        clearNotice()
        tableSelection = next
        saveDraft()
    }

    /// Every selected band shares the same columns. Only the grabbed band's rows change.
    func resizeCells(tableID: String, replacingRows original: ClosedRange<Int>, rows: ClosedRange<Int>,
                     columns: ClosedRange<Int>) {
        guard case .idle = phase, isSelectingCells, let table = selectedTable, table.id == tableID,
              var current = tableSelection, let previousColumns = selectedColumnRange,
              table.contains(rows: original, columns: previousColumns), table.contains(rows: rows, columns: columns),
              current.rows.isSuperset(of: original), !current.rows.contains(original.lowerBound - 1),
              !current.rows.contains(original.upperBound + 1) else { return }
        current.rows.subtract(original)
        if let drags = current.rowDrags {
            // Rows the band keeps keep their drag. Rows it gains take the drag of the band's nearest row.
            current.rowDrags = drags.filter { !original.contains($0.key) }
            for row in Set(rows).subtracting(current.rows) {
                current.rowDrags?[row] = drags[min(max(row, original.lowerBound), original.upperBound)]
            }
        }
        current.rows.formUnion(rows)
        workCount += 1
        forgetRemovals(overlapping: rows, replacingAll: current.columns != columns)
        current.columns = columns
        clearNotice()
        tableSelection = current
        saveDraft()
    }

    func setIncludesTableHeaders(_ enabled: Bool) {
        guard isSelectingCells, includesTableHeaders != enabled else { return }
        workCount += 1
        tableSelection?.includesHeaders = enabled
        saveDraft()
    }

    func removeCells(tableID: String, rows: ClosedRange<Int>, columns: ClosedRange<Int>) {
        guard case .idle = phase, isSelectingCells, let table = selectedTable, table.id == tableID,
              table.contains(rows: rows, columns: columns), selectedColumnRange == columns,
              tableSelection?.rows.isSuperset(of: rows) == true else { return }
        removeRows(Set(rows))
    }

    @discardableResult
    private func removeRows(_ rows: Set<Int>) -> Bool {
        guard var selection = tableSelection, !rows.isEmpty, rows.isSubset(of: selection.rows) else { return false }
        removals.append(.rows(rows, drags: (selection.rowDrags ?? [:]).filter { rows.contains($0.key) }))
        selection.rows.subtract(rows)
        selection.rowDrags = selection.rowDrags?.filter { !rows.contains($0.key) }
        tableSelection = selection
        clearNotice()
        saveDraft()
        return true
    }

    /// A removed block that shares rows with a newer drag can't come back beside it. A drag that replaces the selection or
    /// changes its table or columns leaves nothing to bring back.
    private func forgetRemovals(overlapping rows: ClosedRange<Int>, replacingAll: Bool) {
        removals.removeAll { removal in
            guard !replacingAll, case .rows(let removed, _) = removal else { return true }
            return !removed.isDisjoint(with: rows)
        }
    }

    func tableCellText(row: Int, column: Int) -> String {
        guard let selectedTable, let tableSelection else { return "" }
        return tableSelection.text(in: selectedTable, row: row, column: column)
    }

    /// The cells of each table that show something in the picture, though the reader found no text there.
    var unreadCells: [String: Set<TableCell>] { result?.document?.unreadCells ?? [:] }

    func isTableCellUnread(row: Int, column: Int) -> Bool {
        guard let selectedTable else { return false }
        return unreadCells[selectedTable.id]?.contains(TableCell(row: row, column: column)) == true
    }

    func editTableCell(row: Int, column: Int, text: String) {
        guard case .idle = phase, isSelectingCells, let selectedTable,
              selectedColumnRange?.contains(column) == true,
              tableSelection?.rows.contains(row) == true || (row == 0 && includesTableHeaders) else { return }
        // A field also hands its text over when it merely loses the keyboard.
        if text != tableCellText(row: row, column: column) { workCount += 1 }
        tableSelection?.setText(text, in: selectedTable, row: row, column: column)
        saveDraft()
    }

    @discardableResult
    func copyTable() -> Bool {
        guard canCopyTable, let selectedTable, let tableSelection else { return false }
        let tabular = tableSelection.tsv(in: selectedTable)
        var plain = tabular
        // One cell pastes as its own text, without the quotes that keep a spreadsheet's cells apart. A tab or line break
        // would split it into several cells there, so such a cell keeps them.
        let rows = tableSelection.previewRows(in: selectedTable)
        if rows.count == 1, let row = rows.first, let columns = tableSelection.selectedColumns(in: selectedTable),
           columns.count == 1 {
            let value = tableSelection.text(in: selectedTable, row: row, column: columns.lowerBound)
            if !value.contains(where: { $0 == "\t" || $0.isNewline }) { plain = value }
        }
        return writeToPasteboard(plain, confirmation: "Copied table.", tabular: tabular)
    }
}

private extension Array where Element == String {
    /// Project the old fragment boundaries through a single edit in AppKit's UTF-16 coordinates.
    mutating func replacePreview(with text: String, replacing editedRange: NSRange? = nil) {
        guard count > 1 else {
            if !isEmpty { self[0] = text }
            return
        }
        let old = joined() as NSString
        let new = text as NSString
        let range = editedRange.flatMap { Self.accepts($0, from: old, to: new) ? $0 : nil }
            ?? Self.changedRange(from: old, to: new)
        let replacementLength = new.length - (old.length - range.length)
        var oldEnd = 0
        var start = 0
        for index in indices {
            oldEnd += self[index].utf16.count
            var end: Int
            if index == endIndex - 1 {
                end = new.length
            } else if oldEnd <= range.location {
                end = oldEnd
            } else if oldEnd >= NSMaxRange(range) {
                end = oldEnd + replacementLength - range.length
            } else {
                end = range.location + Swift.min(oldEnd - range.location, replacementLength)
            }
            // Cutting through a surrogate pair would silently substitute U+FFFD.
            if end > 0 && end < new.length && (0xDC00...0xDFFF).contains(new.character(at: end)) { end -= 1 }
            self[index] = new.substring(with: NSRange(location: start, length: end - start))
            start = end
        }
    }

    // IME and multiple-selection operations can report more than one edit before didChangeText.
    private static func accepts(_ range: NSRange, from old: NSString, to new: NSString) -> Bool {
        guard range.location >= 0, range.location <= old.length,
              range.length >= 0, range.length <= old.length - range.location,
              old.length - range.length <= new.length else { return false }
        let suffixLength = old.length - NSMaxRange(range)
        return (0..<range.location).allSatisfy { old.character(at: $0) == new.character(at: $0) }
            && (0..<suffixLength).allSatisfy { old.character(at: old.length - $0 - 1) == new.character(at: new.length - $0 - 1) }
    }

    // Imported native drafts and whole-value replacements have no AppKit edit location.
    private static func changedRange(from old: NSString, to new: NSString) -> NSRange {
        let limit = Swift.min(old.length, new.length)
        var prefix = 0
        while prefix < limit && old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix && old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) {
            suffix += 1
        }
        return NSRange(location: prefix, length: old.length - prefix - suffix)
    }
}
