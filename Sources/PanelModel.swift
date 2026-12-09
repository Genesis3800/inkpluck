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
    var removedCount: Int { plan.affectedIDs.count }
    var newLimit: Int? {
        if case .limit(let limit) = plan.change { return limit }
        return nil
    }
}

struct SelectedFragment: Identifiable {
    let id: UUID
    let span: FragmentSpan
    let cropRect: CGRect
    let crop: CGImage
    var text: String

    init?(_ span: FragmentSpan, in pixels: CGImage, id: UUID = UUID(), text: String? = nil) {
        guard let first = span.boxes.first else { return nil }
        let bounds = span.boxes.reduce(CGRect.null) { $0.union($1) }
        let bitmap = CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        // Include adjacent pixels so letters at the edge of an approximate OCR box remain legible.
        let rect = bounds.insetBy(dx: -max(4, first.height * 0.55), dy: -max(3, first.height * 0.25))
            .integral.intersection(bitmap)
        guard !rect.isEmpty, let crop = pixels.cropping(to: rect) else { return nil }
        self.id = id
        self.span = span
        self.cropRect = rect
        self.crop = crop
        self.text = text ?? span.text
    }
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
        let analysis: ImageAnalysis
        var geometry: Geometry

        var preparingFragments: Bool {
            if case .pending = geometry { return true }
            return false
        }

        var fragmentMap: FragmentMap? {
            if case .ready(let map) = geometry { return map }
            return nil
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var result: Result?
    private(set) var notice: String?
    private(set) var fragments: [SelectedFragment] = []
    private var clearedFragments: [SelectedFragment] = []
    var selection = ""
    private(set) var nativeRanges: [NSRange] = []
    private(set) var mode: ResultViewMode = .verify
    private(set) var activeHistoryID: UUID?
    private(set) var storageConfirmation: StorageConfirmation?
    private(set) var settingsError: String?
    private(set) var isChangingHistory = false

    private let history: ImageHistory?
    private let pasteboard: NSPasteboard
    @ObservationIgnored private var panelVisible = false
    @ObservationIgnored private var fullViewOpen = false
    @ObservationIgnored private var clearingHistory = false
    @ObservationIgnored private var settingsSession = UUID()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var geometryTask: Task<Void, Never>?
    @ObservationIgnored private var lastClipboardVersion: Int?
    @ObservationIgnored private var savedImageRanges: [NSRange]?
    @ObservationIgnored private var confirmation: Task<Void, Never>?

    init(pasteboard: NSPasteboard = .general, historyStore: HistoryStore? = nil) {
        self.pasteboard = pasteboard
        self.history = historyStore.map { ImageHistory(store: $0, pasteboard: pasteboard) }
    }

    var hasHistory: Bool { history != nil }
    var historyEntries: [HistoryEntry] { history?.entries ?? [] }
    var historySearch: HistorySearch? { history?.search }
    var filteredHistoryEntries: [HistoryEntry] {
        guard let history, history.search.isFiltering else { return historyEntries }
        let hits = history.search.matches
        return history.entries.filter { hits.contains($0.id) }
    }
    var needsHistoryTrim: Bool { historyEntries.count > HistorySettings.imageLimits.upperBound }
    var historyNotice: String? {
        if let notice = history?.notice { return notice }
        return needsHistoryTrim ? "Review the trim in Manage History to save new images." : nil
    }
    var backgroundAccessAllowed: Bool {
        history?.access == .default || history?.access == .alwaysAllow
    }

    func startHistory() {
        history?.start { [weak self] in self?.showInitialHistory() }
    }

    func finishHistory() async { await history?.finish() }
    func stopHistoryCapture() -> Task<Void, Never>? { history?.stopCapturing() }
    func requestHistoryAccess() { history?.requestAccess() }

    var imageLimit: Int { history?.limit ?? 20 }
    var storageBytes: Int64? {
        guard let history, history.isReady else { return nil }
        return history.usedBytes + history.search.storageBytes
    }
    var automaticCollection: Bool { !(history?.isPaused ?? false) }
    var historySettingsReady: Bool { history?.isReady == true }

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

    private func requestChange(_ plan: HistoryChangePlan) async {
        guard historySettingsReady, !isChangingHistory else { return }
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
        guard let confirmation = storageConfirmation, !isChangingHistory else { return }
        storageConfirmation = nil
        await applyStorageChange(confirmation.plan)
    }

    private func applyStorageChange(_ plan: HistoryChangePlan) async {
        guard let history else { return }
        let session = settingsSession
        isChangingHistory = true
        clearingHistory = plan.change == .clear
        defer { isChangingHistory = false; clearingHistory = false }
        var proposal = plan
        do {
            while true {
                switch try await history.apply(proposal) {
                case .applied:
                    if clearingHistory {
                        invalidateWork()
                        geometryTask?.cancel()
                        geometryTask = nil
                        activeHistoryID = nil
                        result = nil
                        mode = .verify
                        clearedFragments = []
                        clearSelection()
                        clearNotice()
                    }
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

    private func showInitialHistory() {
        guard panelVisible || fullViewOpen, !clearingHistory, result == nil, work == nil, let history else { return }
        let previous = history.entries.first { $0.id == history.preferredID && $0.thumbnail != nil }
        if let entry = previous ?? history.entries.first(where: { $0.thumbnail != nil }) { selectHistory(entry.id) }
    }

    func selectHistory(_ id: UUID) {
        guard let history, history.entries.contains(where: { $0.id == id }) else { return }
        if activeHistoryID == id, result != nil {
            invalidateWork()
            return
        }
        start {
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
        mode == .transcript || fragments.isEmpty ? selection : fragments.lazy.map(\.text).joined()
    }

    var hasSelection: Bool {
        (mode == .verify && !fragments.isEmpty) || !selection.isEmpty
    }

    var hasTextOnlySelection: Bool {
        !selection.isEmpty && (mode == .transcript || fragments.isEmpty)
    }

    var canUndoClearFragments: Bool { !clearedFragments.isEmpty }

    var canCopySelection: Bool {
        guard case .idle = phase, result != nil else { return false }
        if mode == .verify && !fragments.isEmpty {
            return fragments.contains { !$0.text.isEmpty }
        }
        return !selection.isEmpty
    }

    func selectNative(_ text: String, ranges: [NSRange], image: NSImage, mode sourceMode: ResultViewMode) {
        guard result?.image === image, mode == sourceMode, case .idle = phase else { return }
        selectNative(text, ranges: ranges)
    }

    func selectNative(_ text: String, ranges: [NSRange]) {
        guard mode == .transcript, selection != text || nativeRanges != ranges else { return }
        savedImageRanges = nil
        selection = text
        nativeRanges = ranges
        saveDraft()
    }

    func clearSelection() {
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        if mode == .verify { fragments.removeAll() }
        saveDraft()
    }

    func clearAllFragments() {
        guard case .idle = phase, mode == .verify, !fragments.isEmpty else { return }
        clearNotice()
        clearedFragments = fragments
        clearSelection()
    }

    func undoClearFragments() {
        guard case .idle = phase, mode == .verify, canUndoClearFragments else { return }
        clearNotice()
        fragments = clearedFragments
        clearedFragments = []
        saveDraft()
    }

    private func saveDraft() {
        guard let history, let id = activeHistoryID else { return }
        let saved = fragments.map { SavedFragment(id: $0.id, span: $0.span, text: $0.text) }
        let draft = SavedSelection(fragments: saved, nativeText: selection, nativeRanges: savedImageRanges ?? nativeRanges,
                                   mode: mode, preservesImageText: savedImageRanges == nil ? nil : true)
        history.save(draft, for: id)
    }

    func commitFragment(_ span: FragmentSpan, additive: Bool) {
        guard case .idle = phase, mode == .verify, let result, let map = result.fragmentMap else { return }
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
        let additions = ranges.compactMap { map.span(in: $0) }.compactMap { SelectedFragment($0, in: result.pixels) }
        guard !additions.isEmpty else { return }
        clearNotice()
        clearedFragments = []
        savedImageRanges = nil
        selection = ""
        nativeRanges = []
        if additive { fragments.append(contentsOf: additions) } else { fragments = additions }
        saveDraft()
    }

    func editFragment(_ id: UUID, text: String) {
        guard let index = fragments.firstIndex(where: { $0.id == id }) else { return }
        fragments[index].text = text
        saveDraft()
    }

    func removeFragment(_ id: UUID) {
        fragments.removeAll { $0.id == id }
        saveDraft()
    }

    func reportUnmappedAddition() {
        clearNotice()
        notice = "Couldn’t locate letters there. Your earlier selections are still available."
    }

    func opened() {
        panelVisible = true
        prepareFragmentsIfNeeded()
        if let history {
            startHistory()
            history.checkClipboard()
            showInitialHistory()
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
        guard !panelVisible, !fullViewOpen else { return }
        invalidateWork()
        geometryTask?.cancel()
        geometryTask = nil
        clearNotice()
    }

    private func invalidateWork() {
        work?.cancel()
        work = nil
        phase = .idle
        historySearch?.prioritizeEditor(false)
    }

    private func clearNotice() {
        confirmation?.cancel()
        confirmation = nil
        notice = nil
    }

    private func start(
        automaticVersion: Int? = nil,
        load: @escaping @MainActor () async throws -> (CGImage, UUID?)
    ) {
        invalidateWork()
        clearNotice()
        guard ImageAnalyzer.isSupported else {
            notice = "Live Text is unavailable on this Mac."
            return
        }
        phase = .reading
        historySearch?.prioritizeEditor(true)
        work = Task(name: "Import and recognize image") { [weak self] in
            guard !Task.isCancelled, let self else { return }
            defer {
                // A replacement import owns the panel as soon as this task is cancelled.
                if !Task.isCancelled {
                    phase = .idle
                    work = nil
                    historySearch?.prioritizeEditor(false)
                    if let automaticVersion { lastClipboardVersion = automaticVersion }
                }
            }
            do {
                let (pixels, id) = try await load()
                try Task.checkCancellation()
                let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
                phase = .recognizing(image)
                let analysis = try await Self.recognize(pixels)
                try Task.checkCancellation()
                if let id { historySearch?.offerOriginal(analysis.transcript, for: id) }
                geometryTask?.cancel()
                geometryTask = nil
                let draft = id.flatMap { history?.draft(for: $0) } ?? SavedSelection()
                clearedFragments = []
                mode = draft.mode
                selection = draft.nativeText
                nativeRanges = draft.trustedRanges(in: analysis.transcript)
                fragments = draft.fragments.compactMap {
                    SelectedFragment($0.span, in: pixels, id: $0.id, text: $0.text)
                }
                let savedImageText = draft.preservesImageText == true || mode == .verify
                savedImageRanges = savedImageText && fragments.isEmpty && !selection.isEmpty ? draft.nativeRanges : nil
                activeHistoryID = id
                if let id { history?.activate(id) }
                result = Result(image: image, pixels: pixels, analysis: analysis,
                                geometry: analysis.transcript.isEmpty ? .ready(nil) : .pending)
                prepareFragmentsIfNeeded()
            } catch {
                guard !Task.isCancelled else { return }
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

    // Copy All and the transcript are usable while character coordinates are still being computed.
    private func prepareFragmentsIfNeeded() {
        guard geometryTask == nil, let result, result.preparingFragments else { return }
        let pixels = result.pixels
        let transcript = result.analysis.transcript
        geometryTask = Task(name: "Locate selectable characters") { [weak self] in
            let map = try? await FragmentMap.recognize(in: pixels, referenceText: transcript)
            guard !Task.isCancelled, let self, self.result?.pixels === pixels else { return }
            self.result?.geometry = .ready(map?.isEmpty == false ? map : nil)
            self.geometryTask = nil
            if self.restoreImageRangesIfPossible() { self.saveDraft() }
        }
    }

    @discardableResult
    private func restoreImageRangesIfPossible() -> Bool {
        guard mode == .verify, let savedImageRanges, !savedImageRanges.isEmpty,
              nativeRanges.count == savedImageRanges.count, let result, let map = result.fragmentMap,
              let spans = map.restoredSpans(for: nativeRanges, in: result.analysis.transcript) else { return false }
        let restored = spans.compactMap { SelectedFragment($0, in: result.pixels) }
        // Keep the entire original selection copyable if part of the geometry is missing.
        guard restored.count == spans.count else { return false }
        fragments = restored
        selection = ""
        nativeRanges = []
        self.savedImageRanges = nil
        return true
    }

    // Transfer the fresh analysis once. The main actor owns it for the rest of its lifetime.
    @concurrent static func recognize(_ pixels: CGImage) async throws -> sending ImageAnalysis {
        try Task.checkCancellation()
        return try await ImageAnalyzer().analyze(pixels, orientation: .up, configuration: .init(.text))
    }

    func copy(all: Bool) {
        guard case .idle = phase, let result else { return }
        let string = all ? result.analysis.transcript : selectionText
        guard !string.isEmpty else { return }
        clearNotice()
        pasteboard.clearContents()
        guard pasteboard.setString(string, forType: .string) else {
            notice = "Couldn’t write to the clipboard. Try copying again."
            return
        }
        lastClipboardVersion = pasteboard.changeCount
        notice = all ? "Copied all text." : "Copied selection."
        confirmation = Task(name: "Clear copy confirmation") { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}
