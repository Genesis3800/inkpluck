import AppKit
import Observation
import Synchronization

enum UpdateCheckpointError: LocalizedError {
    case changingHistory, missingImage

    var errorDescription: String? {
        switch self {
        case .changingHistory:
            "History is being updated. Try installing again in a moment."
        case .missingImage:
            "This image isn’t in history. Copy your edited text and clear the selection before installing."
        }
    }
}

/// Saves clipboard changes independently of which screenshot the panel is displaying.
@MainActor
@Observable
final class ImageHistory {
    private(set) var entries: [HistoryEntry] = []
    private(set) var preferredID: UUID?
    private(set) var access: NSPasteboard.AccessBehavior
    private(set) var notice: String?
    private(set) var limit = 20
    private(set) var isPaused = false
    private(set) var usedBytes: Int64 = 0
    private(set) var isReady = false
    private(set) var cleanupPending = false
    private(set) var needsRepair = false
    private(set) var skippedFromLastCopy = 0
    let search: HistorySearch
    let readings: ImageReadings
    @ObservationIgnored var onMissingDraft: ((UUID) -> Void)?
    @ObservationIgnored var onHistoryCleared: ((Set<UUID>, Bool) -> Void)?

    private let store: HistoryStore
    private let pasteboard: NSPasteboard
    @ObservationIgnored private var monitor: ClipboardMonitor?
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var displayUpdates: Task<Void, Never>?
    @ObservationIgnored private var commands: AsyncStream<Command>.Continuation?
    @ObservationIgnored private var sizes: [UUID: Int64] = [:]
    @ObservationIgnored private var editedSizes: [UUID: HistoryStore.DraftSize] = [:]
    @ObservationIgnored private var pauseRequest: UUID?
    // Defer draft saves while a storage change holds the archive lock.
    @ObservationIgnored private var storageChangesInFlight = 0
    /// What kind of operation showed the notice. The next success of the same kind takes it away.
    private enum NoticeSource { case capture, draftRestore, draftSave, activate }
    @ObservationIgnored private var noticeSource: NoticeSource?
    @ObservationIgnored private var deferredDrafts: [UUID: SavedSelection] = [:]

    private struct Capture: Sendable {
        let input: ImageImport.Input
        let version: HistoryClipboardVersion
        let date: Date
        let promoteExisting: Bool
        let submittedAt: HistoryMoment
    }

    /// Copied files can be copied again, so quitting doesn't wait for the ones still in the queue.
    private final class Quitting: Sendable {
        private let requested = Atomic(false)
        var isRequested: Bool { requested.load(ordering: .relaxed) }
        func request() { requested.store(true, ordering: .relaxed) }
    }
    @ObservationIgnored private let quitting = Quitting()

    enum ClipboardWrite: Sendable {
        case written, superseded, failed
    }

    enum CopyImageResult: Sendable {
        case copied(UUID, clipboard: ClipboardWrite)
        case requiresConfirmation, missing
    }

    private enum Command: Sendable {
        case capture(Capture)
        case copyImage(UUID, allowingSourceRemoval: Bool, entries: [HistoryEntry], limit: Int, isPaused: Bool, clipboardVersion: Int,
                       CheckedContinuation<CopyImageResult, any Error>)
        case copyPicture(UUID, clipboardVersion: Int, CheckedContinuation<Bool, any Error>)
        case pin(UUID, Double?, CheckedContinuation<Void, any Error>)
        case ignore(HistoryClipboardVersion)
        case drain(@Sendable () -> Void)
        case change(HistoryChangePlan, HistoryClipboardVersion, clipboardWasDelivered: Bool, HistoryMoment, CheckedContinuation<HistoryChangeOutcome, any Error>)
        case pause(Bool, HistoryClipboardVersion, UUID, CheckedContinuation<Void, any Error>)
        case repair(CheckedContinuation<Void, any Error>)
    }

    private enum Update: Sendable {
        case inserted(HistoryStore.Insertion)
        case pinned(UUID, Double?, evicted: Set<UUID>)
        /// Answers a request once the list shows what it changed.
        case finished(@Sendable () -> Void)
        case initial(HistoryStore.Snapshot)
        case changed(HistoryChangePlan, HistoryStore.Snapshot, HistoryChangeOutcome, CheckedContinuation<HistoryChangeOutcome, any Error>)
        case changeFailed(HistoryChangePlan, HistoryStore.Snapshot?, any Error, CheckedContinuation<HistoryChangeOutcome, any Error>)
        case paused(HistorySettings, UUID, CheckedContinuation<Void, any Error>)
        case repaired(HistoryStore.Snapshot, CheckedContinuation<Void, any Error>)
        case unavailable(any Error)
        case failure(String)
    }

    init(store: HistoryStore, pasteboard: NSPasteboard, readers: TextReaders = .system,
         preparation: ReaderReadiness.Steps = .system) {
        self.store = store
        let readings = ImageReadings(store: store, readers: readers,
                                     readiness: ReaderReadiness(steps: preparation, clock: readers.clock))
        self.readings = readings
        self.search = HistorySearch(store: store) { [weak readings] id in try await readings?.searchText(for: id) }
        self.pasteboard = pasteboard
        self.access = pasteboard.accessBehavior
        readings.onDocumentText = { [weak self] id, text in self?.search.replaceText(text, for: id) }
        readings.onSaved = { [weak self] id, size in self?.recordSize(size, for: id) }
    }

    func start(restoringAfterUpdate: Bool = false, captureClip: @escaping (NSPasteboard) -> ClipCapture? = { _ in nil },
               onClip: @escaping (ClipCapture, _ isNew: Bool) -> Void = { _, _ in }, isExcluded: @escaping () -> Bool = { false },
               entriesChanged: @escaping () -> Void) {
        guard writer == nil else { return }
        let (stream, input) = AsyncStream<Command>.makeStream()
        let (updates, output) = AsyncStream<Update>.makeStream()
        commands = input
        // The writer can drain during AppKit's termination modal loop, independently of the UI.
        writer = Task(name: "Save image history in order") { @concurrent [store, quitting, boardName = pasteboard.name] in
            do { output.yield(.initial(try await store.snapshot())) }
            catch { output.yield(.unavailable(error)) }
            for await command in stream {
                switch command {
                case .drain(let completion):
                    completion()
                case .capture(let capture):
                    if case .file = capture.input, quitting.isRequested { continue }
                    do {
                        let decoded = try await ImageImport.decodeKeepingSize(capture.input)
                        if let insertion = try await store.capture(decoded.image, at: capture.date, promoteExisting: capture.promoteExisting,
                                                                   automaticClipboard: capture.version, submittedAt: capture.submittedAt,
                                                                   pixelsPerPoint: decoded.pixelsPerPoint) {
                            output.yield(.inserted(insertion))
                        }
                    } catch is ImageImport.Failure {
                        // An advertised clipboard image can disappear while being read.
                    } catch {
                        output.yield(.failure("Couldn’t save the image in history. \(error.localizedDescription)"))
                    }
                case .copyImage(let id, let allowRemoval, var expected, let limit, let paused, let version, let completion):
                    do {
                        let result = try await store.copyImage(id, allowingSourceRemoval: allowRemoval)
                        let response: CopyImageResult
                        switch result {
                        case .copied(let insertion, let png):
                            expected.removeAll { insertion.evicted.contains($0.id) }
                            expected.insert(insertion.entry, at: 0)
                            let clipboard = await Self.writeImage(png, to: boardName, ifVersion: version)
                            response = .copied(insertion.entry.id, clipboard: clipboard)
                        case .requiresConfirmation: response = .requiresConfirmation
                        case .missing: response = .missing
                        }
                        // Another running copy may have reordered the list, removed the clicked
                        // row, or changed the quota. Only scan thumbnails when the sidebar is stale.
                        if (try? store.matchesSidebar(expected, limit: limit, isPaused: paused)) != true,
                           let current = try? await store.snapshot() {
                            output.yield(.initial(current))
                        } else if case .copied(let insertion, _) = result {
                            output.yield(.inserted(insertion))
                        }
                        output.yield(.finished { completion.resume(returning: response) })
                    } catch { completion.resume(throwing: error) }
                case .copyPicture(let id, let version, let completion):
                    do {
                        guard let png = try store.original(id),
                              await Self.writeImage(png, to: boardName, ifVersion: version) == .written else {
                            completion.resume(returning: false)
                            continue
                        }
                        // The picture is on the clipboard, also if its new place can't be saved.
                        if let entry = try? store.promote(id) { output.yield(.inserted(HistoryStore.Insertion(entry: entry))) }
                        output.yield(.finished { completion.resume(returning: true) })
                    } catch { completion.resume(throwing: error) }
                case .pin(let id, let pin, let completion):
                    do {
                        output.yield(.pinned(id, pin, evicted: try store.setPin(pin, for: id)))
                        output.yield(.finished { completion.resume() })
                    } catch {
                        // The list already shows the pin.
                        if let current = try? await store.snapshot() { output.yield(.initial(current)) }
                        output.yield(.finished { completion.resume(throwing: error) })
                    }
                case .ignore(let clipboard):
                    try? store.ignore(clipboard)
                case .change(let plan, let clipboard, let delivered, let date, let completion):
                    do {
                        let outcome = try store.apply(plan, clipboard: clipboard, clipboardWasDelivered: delivered, requestedAt: date)
                        output.yield(.changed(plan, try await store.snapshot(), outcome, completion))
                    } catch { output.yield(.changeFailed(plan, try? await store.snapshot(), error, completion)) }
                case .pause(let paused, let clipboard, let request, let completion):
                    do { output.yield(.paused(try store.setPaused(paused, clipboard: clipboard), request, completion)) }
                    catch { completion.resume(throwing: error) }
                case .repair(let completion):
                    do {
                        try await store.repairIndex { quitting.isRequested }
                        output.yield(.repaired(try await store.snapshot(), completion))
                    } catch { completion.resume(throwing: error) }
                }
            }
            output.finish()
        }
        displayUpdates = Task(name: "Publish image history") { [weak self] in
            for await update in updates {
                guard let self else { return }
                switch update {
                case .initial(let index):
                    if needsRepair {
                        // Another running copy repaired the index while this one was starting.
                        needsRepair = false
                        show(nil)
                    }
                    publish(index)
                    entriesChanged()
                    await search.refreshStorageUsage()
                case .inserted(let insertion):
                    clearNotice(from: .capture)
                    merge(insertion)
                    updateReaderAndSearchEntries()
                    entriesChanged()
                    await search.refreshStorageUsage()
                case .pinned(let id, let pin, let evicted):
                    // The list may have been read again before the pin was saved.
                    showPin(pin, for: id)
                    removeEntries(evicted)
                    updateReaderAndSearchEntries()
                    entriesChanged()
                case .finished(let answer):
                    answer()
                case .changed(let plan, let index, let outcome, let completion):
                    publish(index, after: plan, outcome: outcome)
                    search.reloadIndex()
                    entriesChanged()
                    await search.refreshStorageUsage()
                    completion.resume(returning: outcome)
                case .changeFailed(let plan, let index, let error, let completion):
                    if let index { publish(index, after: plan); entriesChanged() }
                    search.reloadIndex()
                    await search.refreshStorageUsage()
                    completion.resume(throwing: error)
                case .paused(let settings, let request, let completion):
                    if pauseRequest == request {
                        pauseRequest = nil
                        isPaused = settings.isPaused
                        monitor?.paused = isPaused
                        monitor?.ignoredVersion = settings.ignoredClipboard
                        monitor?.checkNow()
                    }
                    completion.resume()
                case .repaired(let index, let completion):
                    needsRepair = false
                    show(nil)
                    publish(index)
                    entriesChanged()
                    monitor?.checkNow()
                    await search.refreshStorageUsage()
                    completion.resume()
                case .unavailable(let error):
                    reportUnavailable(error, doing: "load image history")
                    entriesChanged()
                case .failure(let message):
                    if !needsRepair { show(message, from: .capture) }
                    if !isReady { entriesChanged() }
                }
            }
        }
        let launchVersion = pasteboard.changeCount
        var lastVersion: Int?
        var lastDate = Date.distantPast
        let watcher = ClipboardMonitor(pasteboard: pasteboard, onImage: { [pasteboard] version, data in
            var date = Date()
            if version == lastVersion, date <= lastDate {
                date = Date(timeIntervalSinceReferenceDate: lastDate.timeIntervalSinceReferenceDate.nextUp)
            }
            lastVersion = version
            lastDate = date
            let stamp = HistoryClipboardVersion(pasteboard, version: version)
            input.yield(.capture(Capture(input: data, version: stamp, date: date, promoteExisting: version != launchVersion,
                                         submittedAt: .now)))
        }, onCopy: { [weak self] skipped in
            self?.skippedFromLastCopy = skipped
        }, onAccessChange: { [weak self] access in self?.access = access },
           captureClip: captureClip, onClip: { version, clip in onClip(clip, version != launchVersion) }, isExcluded: isExcluded)
        // Read the small preference record before the monitor's first synchronous check.
        // This also permits a launch immediately followed by Quit to flush a new clipboard image.
        do {
            let settings = try store.settings()
            watcher.paused = settings.isPaused
            watcher.ignoredVersion = settings.ignoredClipboard
            watcher.historyLimit = settings.limit
            isPaused = settings.isPaused
            limit = settings.limit
        } catch {
            watcher.paused = true
            reportUnavailable(error, doing: "load capture preferences")
        }
        monitor = watcher
        watcher.suspendedForUpdate = restoringAfterUpdate
        watcher.start()
        // macOS may still have to prepare the document reader, which takes most of a minute the first time.
        readings.readiness.start()
    }

    private func reportUnavailable(_ error: any Error, doing task: String) {
        needsRepair = HistoryStore.needsRepair(error)
        show(needsRepair ? error.localizedDescription + " New copies aren’t saved. Open Settings to repair it."
            : "Couldn’t \(task). \(error.localizedDescription)")
    }

    /// A notice without a source stays until a repair or a restart.
    private func show(_ message: String?, from source: NoticeSource? = nil) {
        notice = message
        noticeSource = message == nil ? nil : source
    }

    private func clearNotice(from source: NoticeSource) {
        if noticeSource == source { show(nil) }
    }

    private func publish(_ snapshot: HistoryStore.Snapshot, after plan: HistoryChangePlan, outcome: HistoryChangeOutcome? = nil) {
        if case .limit = plan.change { publish(snapshot); return }
        // Captures ahead of this change have already reported their own quota evictions.
        var removed = Set(entries.map(\.id)).subtracting(snapshot.entries.lazy.map(\.id))
        if outcome == .applied { removed.formUnion(plan.affectedIDs) }
        publish(snapshot)
        let clearAll = plan.change == .clear && (outcome == .applied || (outcome != nil && entries.isEmpty))
        onHistoryCleared?(removed, clearAll)
    }

    private func publish(_ snapshot: HistoryStore.Snapshot) {
        entries = snapshot.entries
        updateReaderAndSearchEntries()
        preferredID = snapshot.activeID
        limit = snapshot.settings.limit
        monitor?.historyLimit = limit
        isPaused = snapshot.settings.isPaused
        if pauseRequest == nil {
            monitor?.paused = isPaused
            monitor?.ignoredVersion = snapshot.settings.ignoredClipboard
        }
        sizes = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.byteCount) })
        usedBytes = snapshot.usedBytes
        cleanupPending = snapshot.cleanupPending
        // A draft can be saved after the writer reads its snapshot but before the UI sees it.
        editedSizes = editedSizes.filter { id, edit in sizes[id] != nil && edit.savedAt > snapshot.sampledAt }
        for (id, edit) in editedSizes { updateSize(edit.bytes, for: id) }
        isReady = true
    }

    private func updateSize(_ size: Int64, for id: UUID) {
        let previous = sizes.updateValue(size, forKey: id) ?? 0
        usedBytes += size - previous
    }

    private func updateReaderAndSearchEntries() {
        let ids = entries.map(\.id)
        readings.keep(Set(ids))
        search.updateEntries(ids)
    }

    private func merge(_ insertion: HistoryStore.Insertion) {
        // A later deletion can hide a queued promotion before the UI sees it. Use
        // the actual IDs evicted on disk, independent of the sidebar's older order.
        removeEntries(insertion.evicted)
        let entry = insertion.entry
        // A different running copy can clear a row after this writer has queued its thumbnail.
        guard let currentSize = try? store.currentSize(for: entry.id) else { return }
        updateSize(currentSize, for: entry.id)
        if let existing = entries.first(where: { $0.id == entry.id }), existing.date >= entry.date { return }
        let retainedCount = unpinnedCount > HistorySettings.imageLimits.upperBound ? unpinnedCount : limit
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        entries.sort { HistoryStore.isNewer(($0.date, $0.id), than: ($1.date, $1.id)) }
        // Another copy may have freed a slot or raised the limit. Overflow then
        // means the sidebar is stale, not that its oldest row was evicted.
        if unpinnedCount > retainedCount, let indexed = try? store.indexedImageIDs() {
            removeEntries(Set(entries.lazy.map(\.id)).subtracting(indexed))
        }
    }

    /// How many images the limit counts.
    var unpinnedCount: Int { entries.count { $0.pin == nil } }

    private func removeEntries(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        entries.removeAll { ids.contains($0.id) }
        for id in ids {
            usedBytes -= sizes.removeValue(forKey: id) ?? 0
            editedSizes.removeValue(forKey: id)
            if preferredID == id { preferredID = nil }
        }
    }

    func plan(_ change: HistoryChange) -> HistoryChangePlan {
        change.plan(for: entries.map(\.id), pinned: Set(entries.filter { $0.pin != nil }.map(\.id)))
    }

    func apply(_ plan: HistoryChangePlan) async throws -> HistoryChangeOutcome {
        storageChangesInFlight += 1
        defer {
            storageChangesInFlight -= 1
            if storageChangesInFlight == 0 { flushDeferredDrafts() }
        }
        // Queue any available batch before removal, then distinguish a delivered batch
        // from an owner that has claimed the pasteboard but not advertised its images yet.
        if case .clearCustom = plan.change { monitor?.checkNow() }
        let version = HistoryClipboardVersion(pasteboard)
        let delivered = monitor?.settled?.version == version.version
        return try await send { .change(plan, version, clipboardWasDelivered: delivered, .now, $0) }
    }

    func setPaused(_ paused: Bool) async throws {
        guard paused != isPaused || pauseRequest != nil else { return }
        let request = UUID()
        pauseRequest = request
        let version = HistoryClipboardVersion(pasteboard)
        // Stop before any suspension so a copy made while the switch changes cannot slip in.
        monitor?.paused = true
        do {
            try await send { .pause(paused, version, request, $0) }
        } catch {
            if pauseRequest == request {
                pauseRequest = nil
                monitor?.paused = isPaused
            }
            throw error
        }
    }

    /// Rebuilds a damaged list of images from the files that are still saved.
    func repair() async throws {
        try await send { .repair($0) }
    }

    func checkClipboard() { monitor?.checkNow() }
    func pauseCaptureForUpdate(_ drained: @escaping @MainActor () -> Void) {
        // Leave unread clipboard images for next launch. Drain already accepted captures before checking the edited row.
        monitor?.suspendedForUpdate = true
        let notify: @Sendable () -> Void = {
            // Quit can start inside a main-queue action. AppKit runs a nested modal loop
            // there, so a main-queue task cannot deliver the checkpoint.
            let loop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.common.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(loop, modes) { MainActor.assumeIsolated { drained() } }
            CFRunLoopWakeUp(loop)
        }
        guard let commands, case .enqueued = commands.yield(.drain(notify)) else {
            notify()
            return
        }
    }

    func resumeCaptureAfterUpdate() {
        monitor?.suspendedForUpdate = false
        monitor?.checkNow()
    }

    func requestAccess() { monitor?.requestAccess() }

    func stopCapturing() -> Task<Void, Never>? {
        flushDeferredDrafts()
        search.stop()
        if let monitor {
            monitor.checkNow()
            monitor.stop()
            quitting.request()
            // The next launch finds the same copy on the clipboard. A text that was deleted, or a copy from an excluded app,
            // would come in then. Pictures are looked at again, as files still waiting to be read are skipped now.
            if let settled = monitor.settled, !settled.hasPictures, settled.version == pasteboard.changeCount {
                commands?.yield(.ignore(HistoryClipboardVersion(pasteboard, version: settled.version)))
            }
            self.monitor = nil
            commands?.finish()
            commands = nil
        }
        return writer
    }

    func finish() async {
        await stopCapturing()?.value
        await displayUpdates?.value
    }

    // Quit drains the writer in a nested AppKit run loop. Deliver the PNG before the writer
    // finishes, including when a menu action has blocked the main dispatch queue in terminate().
    private nonisolated static func writeImage(_ png: Data, to name: NSPasteboard.Name, ifVersion version: Int) async -> ClipboardWrite {
        await withCheckedContinuation { completion in
            let loop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.common.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(loop, modes) {
                MainActor.assumeIsolated {
                    let item = NSPasteboardItem()
                    guard item.setData(png, forType: .png), item.setString("1", forType: ImageImport.historyCopyType) else {
                        completion.resume(returning: .failed)
                        return
                    }
                    let board = NSPasteboard(name: name)
                    guard board.changeCount == version else {
                        completion.resume(returning: .superseded)
                        return
                    }
                    board.clearContents()
                    completion.resume(returning: board.writeObjects([item]) ? .written : .failed)
                }
            }
            CFRunLoopWakeUp(loop)
        }
    }

    func copyImage(_ id: UUID, allowingSourceRemoval: Bool) async throws -> CopyImageResult {
        monitor?.checkNow()
        return try await send {
            .copyImage(id, allowingSourceRemoval: allowingSourceRemoval, entries: entries, limit: limit, isPaused: isPaused,
                       clipboardVersion: pasteboard.changeCount, $0)
        }
    }

    /// Puts the saved picture on the clipboard and moves it to the top. Returns false if it has left history, or if something
    /// else was copied meanwhile.
    func copyPicture(_ id: UUID) async throws -> Bool {
        monitor?.checkNow()
        return try await send { .copyPicture(id, clipboardVersion: pasteboard.changeCount, $0) }
    }

    func setPin(_ pin: Double?, for id: UUID) async throws {
        // At once, so that the next pin gets a place of its own.
        showPin(pin, for: id)
        try await send { .pin(id, pin, $0) }
    }

    private func showPin(_ pin: Double?, for id: UUID) {
        if let position = entries.firstIndex(where: { $0.id == id }) { entries[position].pin = pin }
    }

    /// Queues a command for the writer, or throws CancellationError once the writer has stopped.
    private func send<Value>(function: String = #function,
                             _ command: (CheckedContinuation<Value, any Error>) -> Command) async throws -> Value {
        try await withCheckedThrowingContinuation(function: function) { completion in
            guard let commands, case .enqueued = commands.yield(command(completion)) else {
                completion.resume(throwing: CancellationError())
                return
            }
        }
    }

    func pixelsPerPoint(for id: UUID) async -> Double { await store.pixelsPerPoint(for: id) }

    func image(for id: UUID) async throws -> CGImage { try await store.image(for: id) }
    func savePicture(_ id: UUID, to url: URL) async throws { try await store.saveOriginal(id, to: url) }
    func transcript(of id: UUID) async -> String? { await store.transcript(of: id) }
    func readingEstimate(for id: UUID) -> Double { store.readingEstimate(for: id) }

    func draft(for id: UUID) -> SavedSelection {
        if let draft = deferredDrafts[id] { return draft }
        do {
            let draft = try store.selection(for: id)
            clearNotice(from: .draftRestore)
            return draft
        } catch {
            show("Couldn’t restore the saved selection. \(error.localizedDescription)", from: .draftRestore)
            return SavedSelection()
        }
    }

    /// Returns true when this draft has reached disk.
    @discardableResult
    func save(_ draft: SavedSelection, for id: UUID) -> Bool {
        if storageChangesInFlight > 0 {
            deferredDrafts[id] = draft
            return false
        }
        return persist(draft, for: id)
    }

    @discardableResult
    private func persist(_ draft: SavedSelection, for id: UUID) -> Bool {
        do {
            if try writeDraft(draft, for: id) { return true }
            onMissingDraft?(id)
        } catch {
            show("Couldn’t save the selection. \(error.localizedDescription)", from: .draftSave)
        }
        return false
    }

    /// A saved reading changed an image's size. Writes made off the main thread can arrive out of order.
    private func recordSize(_ size: HistoryStore.DraftSize, for id: UUID) {
        if let newer = editedSizes[id], newer.savedAt > size.savedAt { return }
        editedSizes[id] = size
        if sizes[id] != nil { updateSize(size.bytes, for: id) }
    }

    private func writeDraft(_ draft: SavedSelection, for id: UUID, makeActive: Bool = false) throws -> Bool {
        guard let size = try store.saveSelection(draft, for: id, makeActive: makeActive) else { return false }
        clearNotice(from: .draftSave)
        editedSizes[id] = size
        if sizes[id] != nil { updateSize(size.bytes, for: id) }
        return true
    }

    func checkpointForUpdate(_ draft: SavedSelection, for id: UUID) throws {
        guard storageChangesInFlight == 0 else { throw UpdateCheckpointError.changingHistory }
        guard try writeDraft(draft, for: id, makeActive: true) else { throw UpdateCheckpointError.missingImage }
    }

    private func flushDeferredDrafts() {
        for (id, draft) in deferredDrafts { persist(draft, for: id) }
        deferredDrafts.removeAll()
    }

    func activate(_ id: UUID?) {
        preferredID = id
        do {
            try store.setActive(id)
            clearNotice(from: .activate)
        } catch { show("Couldn’t save the current image. \(error.localizedDescription)", from: .activate) }
    }
}
