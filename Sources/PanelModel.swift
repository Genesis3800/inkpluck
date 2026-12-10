import AppKit
import Observation
import VisionKit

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

struct StorageConfirmation: Identifiable {
    let id = UUID()
    let plan: HistoryChangePlan
    var numberedEntries: [NumberedHistoryEntry] = []
    var removedCount: Int { plan.affectedIDs.count }
}

@MainActor
@Observable
final class PanelModel {
    enum Phase {
        case idle
        case reading
        case recognizing(NSImage)
    }

    struct Result {
        enum Geometry {
            case pending
            case ready(FragmentMap?)
        }

        let image: NSImage
        let pixels: CGImage
        let analysis: Recognition
        var geometry: Geometry
        var links = ImageLinks()
        var document: DocumentLayout?

        var preparingFragments: Bool {
            if case .pending = geometry { return true }
            return false
        }

        var fragmentMap: FragmentMap? {
            if case .ready(let map) = geometry { return map }
            return nil
        }
    }

    /// The transcript is all Inkpluck uses from VisionKit's analysis.
    struct Recognition: Sendable { let transcript: String }

    /// What Vision found in a screenshot the user has already opened.
    private struct Located {
        let map: FragmentMap?
        let links: ImageLinks
        var document: DocumentLayout?
    }

    private(set) var phase: Phase = .idle
    private(set) var result: Result?
    private(set) var notice: String?
    private(set) var fragments: [SelectedFragment] = []
    private(set) var tableSelection: TableSelection?
    private var clearedSelection: SavedSelection?
    private var previewBeforeJoining: [String]?
    private(set) var selection = ""
    private var nativePreview: String?
    private(set) var nativeRanges: [NSRange] = []
    private(set) var mode: ResultViewMode = .verify
    private(set) var activeHistoryID: UUID?
    private var missingDraftID: UUID?
    private(set) var storageConfirmation: StorageConfirmation?
    private(set) var settingsError: String?
    private(set) var isChangingHistory = false

    private let history: ImageHistory?
    private let pasteboard: NSPasteboard
    private let recognizeDocument: @Sendable (CGImage, Bool) async throws -> DocumentLayout
    private let openAddress: (URL) -> Bool
    @ObservationIgnored private var panelVisible = false
    @ObservationIgnored private var fullViewOpen = false
    @ObservationIgnored private var restoringAfterUpdate = false
    // A screenshot newer than this one is what the user has come to see.
    @ObservationIgnored private var newestSeen: Date?
    // Copies made before the panel opened can still be on their way into history.
    @ObservationIgnored private var followsCopiesUntil: Date?
    @ObservationIgnored private var keepsEditorOnOpen = false
    @ObservationIgnored private var finishingUpdate = false
    @ObservationIgnored private var clearingHistory = false
    @ObservationIgnored private var settingsSession = UUID()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var loadingHistoryID: UUID?
    @ObservationIgnored private var geometryTask: Task<Void, Never>?
    @ObservationIgnored private var documentTask: Task<Void, Never>?
    // A new image's characters are located while its transcript is being read.
    @ObservationIgnored private var reading: (pixels: CGImage, task: Task<FragmentMap.Reading, any Error>)?
    // Going back to a recent screenshot does not repeat recognition. The latest is last.
    @ObservationIgnored private var located: [(id: UUID, found: Located)] = []
    private static let locatedLimit = 20
    @ObservationIgnored private var lastClipboardVersion: Int?
    @ObservationIgnored private var savedImageRanges: [NSRange]?
    @ObservationIgnored private var confirmation: Task<Void, Never>?

    init(pasteboard: NSPasteboard = .general, historyStore: HistoryStore? = nil,
         recognizeDocument: @escaping @Sendable (CGImage, Bool) async throws -> DocumentLayout = DocumentLayout.recognize(in:locatingTextLinks:),
         openAddress: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.pasteboard = pasteboard
        self.recognizeDocument = recognizeDocument
        self.openAddress = openAddress
        self.history = historyStore.map { ImageHistory(store: $0, pasteboard: pasteboard) }
        self.history?.onHistoryCleared = { [weak self] removed, clearAll in
            self?.discardRemovedImages(removed, clearAll: clearAll)
        }
        self.history?.onMissingDraft = { [weak self] id in
            if self?.activeHistoryID == id { self?.missingDraftID = id }
        }
    }

    var evictedDraftNotice: String? {
        guard let id = activeHistoryID, let history,
              missingDraftID == id || (history.isReady && !history.entries.contains { $0.id == id }) else { return nil }
        return "This image has left history. Copy your text to keep it."
    }

    var footerNotice: String? { notice ?? evictedDraftNotice }

    var hasHistory: Bool { history != nil }
    var historyEntries: [HistoryEntry] { history?.entries ?? [] }
    var historySearch: HistorySearch? { history?.search }
    var filteredHistoryEntries: [NumberedHistoryEntry] {
        guard let history else { return [] }
        let matches = history.search.isFiltering ? history.search.matches : nil
        return history.entries.enumerated().compactMap { offset, entry in
            guard matches?.contains(entry.id) != false else { return nil }
            return NumberedHistoryEntry(number: offset + 1, entry: entry)
        }
    }
    var needsHistoryTrim: Bool { historyEntries.count > HistorySettings.imageLimits.upperBound }
    var historyNotice: String? {
        if let notice = history?.notice { return notice }
        if let skipped = history?.skippedFromLastCopy, skipped > 0 {
            return skipped == 1 ? "Skipped 1 image from this copy." : "Skipped \(skipped) images from this copy."
        }
        return needsHistoryTrim ? "Review the trim in Manage History to save new images." : nil
    }
    var backgroundAccessAllowed: Bool {
        history?.access == .default || history?.access == .alwaysAllow
    }

    func startHistory(restoringAfterUpdate: Bool = false) {
        if restoringAfterUpdate {
            self.restoringAfterUpdate = true
            keepsEditorOnOpen = true
        }
        history?.start(restoringAfterUpdate: restoringAfterUpdate) { [weak self] in
            guard let self, let history else { return }
            if newestSeen == nil, history.isReady { newestSeen = history.entries.first?.date ?? .distantPast }
            showHistory()
        }
    }

    func finishHistory() async { await history?.finish() }
    func prepareForUpdateRelaunch() throws {
        guard !isChangingHistory, work == nil else { throw UpdateCheckpointError.changingHistory }
        guard !fragments.isEmpty || !selection.isEmpty || tableSelection?.rows.isEmpty == false else { return }
        guard let history, let id = activeHistoryID else { throw UpdateCheckpointError.missingImage }
        try history.checkpointForUpdate(currentDraft, for: id)
    }

    func finishEditingForUpdate() async throws {
        finishingUpdate = true
        await history?.pauseCaptureForUpdate()
        do { try prepareForUpdateRelaunch() }
        catch {
            resumeAfterFailedUpdate()
            throw error
        }
    }

    func resumeAfterFailedUpdate() {
        guard finishingUpdate else { return }
        finishingUpdate = false
        history?.resumeCaptureAfterUpdate()
    }

    func stopHistoryCapture() -> Task<Void, Never>? { history?.stopCapturing() }
    func requestHistoryAccess() { history?.requestAccess() }

    var imageLimit: Int { history?.limit ?? 20 }
    var storageBytes: Int64? {
        guard let history, history.isReady else { return nil }
        return history.usedBytes + history.search.storageBytes
    }
    var automaticCollection: Bool { !(history?.isPaused ?? false) && !historyNeedsRepair }
    var historySettingsReady: Bool { history?.isReady == true }
    var historyNeedsRepair: Bool { history?.needsRepair == true }

    func repairHistory() async {
        guard let history, history.needsRepair, !isChangingHistory, !finishingUpdate else { return }
        isChangingHistory = true
        defer { isChangingHistory = false }
        settingsError = nil
        do { try await history.repair() }
        catch { settingsError = "Couldn’t repair image history. \(error.localizedDescription)" }
    }

    func setAutomaticCollection(_ enabled: Bool) async {
        guard let history, history.isReady, !isChangingHistory else { return }
        isChangingHistory = true
        defer { isChangingHistory = false }
        settingsError = nil
        do { try await history.setPaused(!enabled) }
        catch { settingsError = "Couldn’t change automatic collection. \(error.localizedDescription)" }
    }

    func requestImageLimit(_ limit: Int) async {
        guard HistorySettings.imageLimits.contains(limit), let history else { return }
        await requestChange(history.plan(.limit(limit)))
    }

    func requestClearHistory() async {
        guard let history else { return }
        await requestChange(history.plan(.clear))
    }

    private let missingCustomImages = "Some selected images are no longer in history. Enter the numbers again."

    func requestClearCustom(_ numbers: ClosedRange<Int>, in frozenEntries: [HistoryEntry]) {
        guard historySettingsReady, !isChangingHistory, !finishingUpdate, let history,
              numbers.lowerBound >= 1, numbers.upperBound <= frozenEntries.count else { return }
        let entries = frozenEntries[(numbers.lowerBound - 1)..<numbers.upperBound]
        let plan = HistoryChangePlan(change: .clearCustom(numbers), affectedIDs: Set(entries.map(\.id)))
        guard plan.affectedIDs.isSubset(of: Set(history.entries.map(\.id))) else {
            settingsError = missingCustomImages
            return
        }
        settingsError = nil
        storageConfirmation = StorageConfirmation(plan: plan, numberedEntries: zip(numbers, entries).map(NumberedHistoryEntry.init))
    }

    /// Deletes one image after the user has confirmed it in the sidebar.
    func deleteImage(_ id: UUID) async {
        guard historySettingsReady, !isChangingHistory, !finishingUpdate, storageConfirmation == nil,
              let position = historyEntries.firstIndex(where: { $0.id == id }) else { return }
        settingsError = nil
        clearNotice()
        let number = position + 1
        await applyStorageChange(HistoryChangePlan(change: .clearCustom(number...number), affectedIDs: [id]))
        // Another running copy may have deleted it first. Report only an image that is still here.
        if historyEntries.contains(where: { $0.id == id }) { notice = settingsError }
        settingsError = nil
        showHistory()
    }

    private func requestChange(_ plan: HistoryChangePlan) async {
        guard historySettingsReady, !isChangingHistory, !finishingUpdate else { return }
        settingsError = nil
        if !plan.affectedIDs.isEmpty {
            storageConfirmation = StorageConfirmation(plan: plan)
        } else if case .limit = plan.change {
            await applyStorageChange(plan)
        }
    }

    func cancelStorageChange() {
        storageConfirmation = nil
        settingsSession = UUID()
    }

    func confirmStorageChange() async {
        guard let confirmation = storageConfirmation, !isChangingHistory, !finishingUpdate else { return }
        storageConfirmation = nil
        await applyStorageChange(confirmation.plan)
    }

    private func applyStorageChange(_ plan: HistoryChangePlan) async {
        guard let history else { return }
        let session = settingsSession
        isChangingHistory = true
        switch plan.change {
        case .clearCustom, .clear: clearingHistory = true
        case .limit: clearingHistory = false
        }
        defer { isChangingHistory = false; clearingHistory = false }
        var proposal = plan
        do {
            while true {
                let outcome = try await history.apply(proposal)
                switch outcome {
                case .applied:
                    return
                case .targetsMissing:
                    if session == settingsSession { settingsError = missingCustomImages }
                    return
                case .stale(let updated):
                    guard session == settingsSession else { return }
                    if !updated.affectedIDs.isEmpty {
                        storageConfirmation = StorageConfirmation(plan: updated)
                        return
                    }
                    guard case .limit = updated.change else { return }
                    proposal = updated
                }
            }
        } catch {
            settingsError = "Couldn’t update image history. \(error.localizedDescription)"
        }
    }

    private func discardRemovedImages(_ removed: Set<UUID>, clearAll: Bool) {
        located.removeAll { clearAll || removed.contains($0.id) }
        if clearAll || loadingHistoryID.map(removed.contains) == true {
            invalidateWork()
            finishUpdateRestoration()
        }
        guard clearAll || activeHistoryID.map(removed.contains) == true else { return }
        geometryTask?.cancel()
        geometryTask = nil
        documentTask?.cancel()
        documentTask = nil
        tableSelection = nil
        activeHistoryID = nil
        result = nil
        mode = .verify
        clearedSelection = nil
        clearSelection()
        clearNotice()
    }

    private func showHistory() {
        guard panelVisible || fullViewOpen || restoringAfterUpdate, !clearingHistory, let history else { return }
        if let copied = newScreenshot {
            show(copied)
            return
        }
        guard result == nil, work == nil else { return }
        let previous = history.entries.first { $0.id == history.preferredID && $0.thumbnail != nil }
        if let entry = previous ?? history.entries.first(where: { $0.thumbnail != nil }) { show(entry.id) }
        else if history.isReady || history.notice != nil { finishUpdateRestoration() }
    }

    /// A screenshot copied while the panel was closed replaces the one on display, whose edits are already saved.
    private var newScreenshot: UUID? {
        guard panelVisible, !fullViewOpen, !restoringAfterUpdate, let followsCopiesUntil, let newestSeen,
              let newest = history?.entries.first, newest.thumbnail != nil, newest.date > newestSeen, newest.date <= followsCopiesUntil,
              newest.id != activeHistoryID, newest.id != loadingHistoryID else { return nil }
        // Text on an image that isn't in history exists only in the editor.
        let isSaved = activeHistoryID != nil && evictedDraftNotice == nil
        return isSaved || (!hasSelection && tableSelection == nil) ? newest.id : nil
    }

    private func finishUpdateRestoration() {
        guard restoringAfterUpdate else { return }
        restoringAfterUpdate = false
        history?.resumeCaptureAfterUpdate()
    }

    func selectHistory(_ id: UUID) {
        followsCopiesUntil = nil
        show(id)
    }

    private func show(_ id: UUID) {
        guard !finishingUpdate, let history, history.entries.contains(where: { $0.id == id }) else { return }
        if activeHistoryID == id, result != nil {
            invalidateWork()
            return
        }
        start(historyID: id) {
            let pixels = try await history.image(for: id)
            return (pixels, id)
        }
    }

    func changeMode(_ mode: ResultViewMode) {
        guard mode != self.mode else { return }
        self.mode = mode
        // Image fragments keep their edits while the transcript is open.
        if mode == .verify {
            if savedImageRanges == nil {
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
        savedImageRanges = nil
        clearedSelection = nil
        nativePreview = nil
        selection = text
        nativeRanges = ranges
        saveDraft()
    }

    private func clearSelection() {
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        nativePreview = nil
        if mode == .verify { fragments.removeAll() }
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
        clearNotice()
        if mode == .verify { fragments = clearedSelection.fragments }
        restoreNativeText(clearedSelection, transcript: result.analysis.transcript)
        self.clearedSelection = nil
        restoreImageRangesIfPossible()
        saveDraft()
    }

    private var currentDraft: SavedSelection {
        SavedSelection(fragments: fragments, nativeText: selection, nativeRanges: savedImageRanges ?? nativeRanges,
                       mode: mode, preservesImageText: savedImageRanges == nil ? nil : true, nativePreview: nativePreview,
                       tableSelection: tableSelection)
    }

    private func saveDraft() {
        followsCopiesUntil = nil // The user is working on this image.
        previewBeforeJoining = nil
        guard let history, let id = activeHistoryID else { return }
        history.save(currentDraft, for: id)
    }

    func beginTextInteraction() {
        // A restored table is still being located. The user's new text work takes priority.
        guard case .idle = phase, mode == .verify, result?.document == nil, tableSelection?.isActive == true else { return }
        tableSelection?.isActive = false
        saveDraft()
    }

    func commitFragment(_ span: FragmentSpan, additive: Bool) {
        guard case .idle = phase, mode == .verify, !isSelectingCells, let result, let map = result.fragmentMap else { return }
        if additive && savedImageRanges != nil {
            clearNotice()
            notice = "The saved text has no image highlight. Open its transcript, or drag without ⌘ to replace it."
            return
        }
        var next = span.range.lowerBound
        var ranges: [Range<Int>] = []
        if additive {
            // Keep edits to previously selected characters when a later drag overlaps them.
            let occupied = fragments.map(\.span.range).sorted { $0.lowerBound < $1.lowerBound }
            for range in occupied where range.overlaps(span.range) {
                if next < range.lowerBound { ranges.append(next..<range.lowerBound) }
                next = max(next, range.upperBound)
            }
        }
        if next < span.range.upperBound { ranges.append(next..<span.range.upperBound) }
        let additions = ranges.compactMap { map.span(in: $0) }.map(SelectedFragment.init)
        guard !additions.isEmpty else { return }
        beginTextInteraction()
        clearNotice()
        clearedSelection = nil
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        nativePreview = nil
        if additive { fragments.append(contentsOf: additions) } else { fragments = additions }
        saveDraft()
    }

    func editCopyPreview(_ text: String, replacing range: NSRange? = nil) {
        guard case .idle = phase, hasSelection, !selectionText.utf8.elementsEqual(text.utf8) else { return }
        beginTextInteraction()
        clearNotice()
        if mode == .verify && !fragments.isEmpty {
            fragments.replacePreview(with: text, replacing: range)
        } else {
            nativePreview = selection.utf8.elementsEqual(text.utf8) ? nil : text
        }
        saveDraft()
    }

    // The editor's undo manager needs the contributions as well as the joined string.
    var previewParts: [String] {
        mode == .verify && !fragments.isEmpty ? fragments.map(\.text) : [selectionText]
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
        let previous = previewParts
        restorePreviewParts(parts)
        previewBeforeJoining = previous
    }

    func undoJoinedLines() {
        guard canUndoJoinedLines, let previous = previewBeforeJoining else { return }
        restorePreviewParts(previous)
    }

    func restorePreviewParts(_ parts: [String]) {
        guard case .idle = phase, hasSelection else { return }
        if mode == .verify && !fragments.isEmpty {
            guard parts.count == fragments.count else { return }
            for index in fragments.indices { fragments[index].text = parts[index] }
            clearNotice()
            saveDraft()
        } else if let text = parts.first {
            editCopyPreview(text)
        }
    }

    func removeFragment(_ id: UUID) {
        fragments.removeAll { $0.id == id }
        saveDraft()
    }

    func reportUnmappedAddition() {
        clearNotice()
        notice = "Couldn’t locate letters there. Your earlier selections are still available."
    }

    func reportUnlocatedText() {
        clearNotice()
        notice = "Part of that text couldn’t be located. Use Show Transcript."
    }

    func opened() {
        let appearing = !panelVisible
        panelVisible = true
        prepareFragmentsIfNeeded()
        if let history {
            startHistory()
            history.checkClipboard()
            if appearing {
                followsCopiesUntil = keepsEditorOnOpen ? nil : Date()
                keepsEditorOnOpen = false
            }
            showHistory()
            return
        }
        guard pasteboard.accessBehavior == .alwaysAllow else { return }
        let version = pasteboard.changeCount
        guard lastClipboardVersion != version else { return }
        start(automaticVersion: version) { [pasteboard] in
            let input = try ImageImport.input(from: pasteboard)
            return (try await ImageImport.decode(input), nil)
        }
    }

    func paste(_ providers: [NSItemProvider]) {
        guard !finishingUpdate else { return }
        followsCopiesUntil = nil
        startHistory()
        let date = Date()
        let submittedAt = HistoryMoment.now
        start { [history] in
            let input = try await ImageImport.input(from: providers)
            let pixels = try await ImageImport.decode(input)
            try Task.checkCancellation()
            let id = await history?.record(pixels, at: date, submittedAt: submittedAt)
            return (pixels, id)
        }
    }

    func dismissed() {
        panelVisible = false
        followsCopiesUntil = nil
        if let newest = history?.entries.first { newestSeen = newest.date }
        // A forgotten search would hide the next screenshot.
        historySearch?.query = ""
        cancelWorkIfHidden()
    }

    func setFullViewOpen(_ open: Bool) {
        fullViewOpen = open
        if open {
            prepareFragmentsIfNeeded()
        } else {
            cancelWorkIfHidden()
        }
    }

    private func cancelWorkIfHidden() {
        guard !panelVisible, !fullViewOpen, !restoringAfterUpdate else { return }
        invalidateWork()
        geometryTask?.cancel()
        geometryTask = nil
        documentTask?.cancel()
        documentTask = nil
        clearNotice()
    }

    private func invalidateWork() {
        work?.cancel()
        work = nil
        cancelReading()
        loadingHistoryID = nil
        phase = .idle
        historySearch?.prioritizeEditor(false)
    }

    private func cancelReading() {
        reading?.task.cancel()
        reading = nil
    }

    private func clearNotice() {
        confirmation?.cancel()
        confirmation = nil
        notice = nil
    }

    private func start(
        automaticVersion: Int? = nil,
        historyID: UUID? = nil,
        load: @escaping @MainActor () async throws -> (CGImage, UUID?)
    ) {
        invalidateWork()
        clearNotice()
        guard ImageAnalyzer.isSupported else {
            notice = "Live Text is unavailable on this Mac."
            finishUpdateRestoration()
            return
        }
        phase = .reading
        loadingHistoryID = historyID
        historySearch?.prioritizeEditor(true)
        work = Task(name: "Import and recognize image") { [weak self] in
            guard !Task.isCancelled, let self else { return }
            defer {
                // A replacement import owns the panel as soon as this task is cancelled.
                if !Task.isCancelled {
                    phase = .idle
                    work = nil
                    loadingHistoryID = nil
                    historySearch?.prioritizeEditor(false)
                    if let automaticVersion { lastClipboardVersion = automaticVersion }
                    finishUpdateRestoration()
                }
            }
            do {
                let (pixels, id) = try await load()
                try Task.checkCancellation()
                loadingHistoryID = id
                let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
                let analysis: Recognition
                // Background indexing has usually read a copied screenshot before the panel opens.
                if let id, let known = historySearch?.original(for: id) {
                    analysis = Recognition(transcript: known)
                } else {
                    phase = .recognizing(image)
                    reading = (pixels, Task(name: "Locate selectable characters") { try await FragmentMap.read(pixels) })
                    analysis = try await Self.recognize(pixels)
                    try Task.checkCancellation()
                }
                if let id { historySearch?.offerOriginal(analysis.transcript, for: id) }
                geometryTask?.cancel()
                geometryTask = nil
                documentTask?.cancel()
                documentTask = nil
                let draft = id.flatMap { history?.draft(for: $0) } ?? SavedSelection()
                clearedSelection = nil
                previewBeforeJoining = nil
                mode = draft.mode
                fragments = draft.fragments
                tableSelection = draft.tableSelection
                restoreNativeText(draft, transcript: analysis.transcript)
                activeHistoryID = id
                missingDraftID = nil
                if let id { history?.activate(id) }
                let earlier = located.last { $0.id == id }?.found
                let geometry: Result.Geometry = if analysis.transcript.isEmpty { .ready(nil) }
                    else if let earlier { .ready(earlier.map) } else { .pending }
                result = Result(image: image, pixels: pixels, analysis: analysis, geometry: geometry,
                                links: earlier?.links ?? ImageLinks(), document: earlier?.document)
                if restoreImageRangesIfPossible() { saveDraft() }
                prepareFragmentsIfNeeded()
                cancelReading() // Nothing claims it when the image has no text.
            } catch {
                // A cancelled import has already released its reading, and a newer one may now own it.
                guard !Task.isCancelled else { return }
                cancelReading()
                if automaticVersion != nil, let failure = error as? ImageImport.Failure {
                    switch failure {
                    case .sensitive, .noImage: return
                    default: break
                    }
                }
                notice = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn’t read the text. Try copying and pasting the screenshot again."
            }
        }
    }

    private func restoreNativeText(_ draft: SavedSelection, transcript: String) {
        selection = draft.nativeText
        nativeRanges = draft.trustedRanges(in: transcript)
        nativePreview = selection.isEmpty ? nil : draft.nativePreview
        let savedImageText = draft.preservesImageText == true || mode == .verify
        savedImageRanges = savedImageText && fragments.isEmpty && !selection.isEmpty ? draft.nativeRanges : nil
    }

    // Copy All and the transcript are usable while character coordinates are still being computed.
    private func prepareFragmentsIfNeeded() {
        prepareDocumentIfNeeded()
        guard geometryTask == nil, let result, result.preparingFragments else { return }
        let pixels = result.pixels
        let transcript = result.analysis.transcript
        // The reading may belong to a newer image that is still loading.
        let started = reading?.pixels === pixels ? reading?.task : nil
        if started != nil { reading = nil }
        geometryTask = Task(name: "Locate selectable characters") { [weak self] in
            let found = try? await Self.locate(in: pixels, transcript: transcript, started: started)
            guard !Task.isCancelled, let self, self.result?.pixels === pixels else { return }
            self.result?.geometry = .ready(found?.map.isEmpty == false ? found?.map : nil)
            self.geometryTask = nil
            if let links = found?.links {
                self.result?.links = links
                self.remember(Located(map: self.result?.fragmentMap, links: links))
            }
            if self.restoreImageRangesIfPossible() { self.saveDraft() }
            self.prepareDocumentIfNeeded()
        }
    }

    // Only the displayed image needs document structure. Give ordinary text selection first use of Vision.
    private func prepareDocumentIfNeeded() {
        guard documentTask == nil, let result, !result.preparingFragments, result.document == nil else { return }
        let pixels = result.pixels
        documentTask = Task(name: "Read screenshot document structure", priority: .utility) { [weak self, recognizeDocument] in
            var document = try? await recognizeDocument(pixels, result.links.needsDocumentLines)
            let links = if let document { await Self.complete(result.links, with: document) } else { result.links }
            document?.lines = []
            guard !Task.isCancelled, let self, self.result?.pixels === pixels else { return }
            self.result?.document = document ?? DocumentLayout()
            self.result?.links = links
            self.documentTask = nil
            // Locating characters can fail. Remember tables only alongside a real result, so the next opening tries again.
            let isLocated = result.analysis.transcript.isEmpty || self.located.contains { $0.id == self.activeHistoryID }
            if let document, isLocated { self.remember(Located(map: self.result?.fragmentMap, links: links, document: document)) }
        }
    }

    @concurrent private static func complete(_ links: ImageLinks, with document: DocumentLayout) async -> ImageLinks {
        var links = links
        links.complete(with: document)
        return links
    }

    @concurrent private static func locate(in pixels: CGImage, transcript: String, started: Task<FragmentMap.Reading, any Error>?)
        async throws -> (map: FragmentMap, links: ImageLinks) {
        try await withTaskCancellationHandler {
            let reading = if let started { try await started.value } else { try await FragmentMap.read(pixels) }
            try Task.checkCancellation()
            async let links = ImageLinks(transcript: transcript, lines: reading.rawLines)
            return (reading.map(referenceText: transcript), await links)
        } onCancel: { started?.cancel() }
    }

    private func remember(_ found: Located) {
        guard let id = activeHistoryID else { return }
        // Forget this ID's earlier result and any image that has left history.
        located.removeAll { old in old.id == id || history?.entries.contains { $0.id == old.id } != true }
        located.append((id, found))
        if located.count > Self.locatedLimit { located.removeFirst() }
    }

    @discardableResult
    private func restoreImageRangesIfPossible() -> Bool {
        guard mode == .verify, let savedImageRanges, !savedImageRanges.isEmpty,
              nativeRanges.count == savedImageRanges.count, let result, let map = result.fragmentMap,
              let spans = map.restoredSpans(for: nativeRanges, in: result.analysis.transcript) else { return false }
        fragments = spans.map(SelectedFragment.init)
        if let nativePreview { fragments.replacePreview(with: nativePreview) }
        nativePreview = nil
        selection = ""
        nativeRanges = []
        self.savedImageRanges = nil
        return true
    }

    @concurrent static func recognize(_ pixels: CGImage) async throws -> Recognition {
        try Task.checkCancellation()
        return Recognition(transcript: try await ImageAnalyzer().analyze(pixels, orientation: .up, configuration: .init(.text)).transcript)
    }

    func copy(all: Bool) {
        guard case .idle = phase, let result else { return }
        if !all && isSelectingCells { copyTable(); return }
        let string = all ? result.analysis.transcript : selectionText
        writeToPasteboard(string, confirmation: all ? "Copied all text." : "Copied selection.")
    }

    func copyPreviewText(_ string: String) {
        guard case .idle = phase, hasSelection else { return }
        writeToPasteboard(string, confirmation: "Copied selection.")
    }

    /// Links have buttons on the image, except while its cells are being selected.
    var links: [ImageLink] { isSelectingCells ? [] : result?.links.placed ?? [] }

    func copyLink(_ link: ImageLink) -> Bool {
        guard case .idle = phase else { return false }
        return writeToPasteboard(link.url.absoluteString, confirmation: "Copied link.")
    }

    func openLink(_ link: ImageLink) -> Bool {
        guard case .idle = phase else { return false }
        clearNotice()
        let opened = openAddress(link.url)
        if !opened { notice = "Couldn’t open the link. Copy it instead." }
        return opened
    }

    @discardableResult
    private func writeToPasteboard(_ string: String, confirmation message: String, tabular: Bool = false) -> Bool {
        guard !string.isEmpty || tabular else { return false }
        clearNotice()
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        if tabular { item.setString(string, forType: .tabularText) }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            notice = "Couldn’t write to the clipboard. Try copying again."
            return false
        }
        lastClipboardVersion = pasteboard.changeCount
        notice = message
        confirmation = Task(name: "Clear copy confirmation") { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
        return true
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
        clearNotice()
        if selectedTable == nil {
            tableSelection = tableSelection?.selectingTable(first.id) ?? TableSelection(tableID: first.id)
        } else {
            tableSelection?.isActive.toggle()
        }
        saveDraft()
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
        if additive { next.rows.formUnion(rows) } else { next.rows = Set(rows) }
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
        current.rows.formUnion(rows)
        current.columns = columns
        clearNotice()
        tableSelection = current
        saveDraft()
    }

    func setIncludesTableHeaders(_ enabled: Bool) {
        guard isSelectingCells, includesTableHeaders != enabled else { return }
        tableSelection?.includesHeaders = enabled
        saveDraft()
    }

    func removeCells(tableID: String, rows: ClosedRange<Int>, columns: ClosedRange<Int>) {
        guard case .idle = phase, isSelectingCells, let table = selectedTable, table.id == tableID,
              table.contains(rows: rows, columns: columns), selectedColumnRange == columns,
              tableSelection?.rows.isSuperset(of: rows) == true else { return }
        tableSelection?.rows.subtract(rows)
        clearNotice()
        saveDraft()
    }

    func tableCellText(row: Int, column: Int) -> String {
        guard let selectedTable, let tableSelection else { return "" }
        return tableSelection.text(in: selectedTable, row: row, column: column)
    }

    func editTableCell(row: Int, column: Int, text: String) {
        guard case .idle = phase, isSelectingCells, let selectedTable,
              selectedColumnRange?.contains(column) == true,
              tableSelection?.rows.contains(row) == true || (row == 0 && includesTableHeaders) else { return }
        tableSelection?.setText(text, in: selectedTable, row: row, column: column)
        saveDraft()
    }

    func copyTable() {
        guard canCopyTable, let selectedTable, let tableSelection else { return }
        writeToPasteboard(tableSelection.tsv(in: selectedTable), confirmation: "Copied table.", tabular: true)
    }
}

private extension Array where Element == SelectedFragment {
    /// Project the old fragment boundaries through a single edit in AppKit's UTF-16 coordinates.
    mutating func replacePreview(with text: String, replacing editedRange: NSRange? = nil) {
        guard count > 1 else {
            if !isEmpty { self[0].text = text }
            return
        }
        let old = lazy.map(\.text).joined() as NSString
        let new = text as NSString
        let range = editedRange.flatMap { Self.accepts($0, from: old, to: new) ? $0 : nil }
            ?? Self.changedRange(from: old, to: new)
        let replacementLength = new.length - (old.length - range.length)
        var oldEnd = 0
        var start = 0
        for index in indices {
            oldEnd += self[index].text.utf16.count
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
            self[index].text = new.substring(with: NSRange(location: start, length: end - start))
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
