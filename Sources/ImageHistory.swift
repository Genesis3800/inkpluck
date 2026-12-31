import AppKit
import Observation
import Synchronization

enum UpdateCheckpointError: LocalizedError {
    case changingHistory

    var errorDescription: String? { "History is being updated. Try installing again in a moment." }
}

/// Saves clipboard changes independently of which screenshot the reader is displaying.
@MainActor
@Observable
final class ImageHistory {
    private(set) var entries: [HistoryEntry] = []
    private(set) var access: NSPasteboard.AccessBehavior
    private(set) var notice: String?
    private(set) var limit = 20
    private(set) var isPaused = false
    /// When the pause ends by itself. Nil while the user has to resume.
    private(set) var pausedUntil: Date?
    /// Nil until the user chooses, and once 1.0.0 or a repair has dropped the choice. Both count as forever.
    private(set) var keepTime: KeepTime?
    private(set) var usedBytes: Int64 = 0
    private(set) var isReady = false
    private(set) var cleanupPending = false
    private(set) var needsRepair = false
    private(set) var skippedFromLastCopy = 0
    /// Pictures shown as unpinned whose unpin isn't saved yet.
    private var unpinsUnderWay = 0
    let search: HistorySearch
    let readings: ImageReadings
    /// Images have left the history: deleted, or pushed out by newer ones.
    @ObservationIgnored var onRemoval: ((Set<UUID>) -> Void)?

    private let store: HistoryStore
    private let pasteboard: NSPasteboard
    /// Where the last copy noticed while Inkpluck runs is kept for the next launch.
    @ObservationIgnored private var noticedCopies: UserDefaults?
    /// The date of the newest text, link, colour or file, which a picture copied now goes above.
    @ObservationIgnored private var newestClip: () -> Date? = { nil }
    @ObservationIgnored private var monitor: ClipboardMonitor?
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var displayUpdates: Task<Void, Never>?
    @ObservationIgnored private var commands: AsyncStream<Command>.Continuation?
    @ObservationIgnored private var sizes: [UUID: Int64] = [:]
    @ObservationIgnored private var editedSizes: [UUID: HistoryStore.DraftSize] = [:]
    @ObservationIgnored private var pauseRequest: UUID?
    @ObservationIgnored private var pauseEnd: Task<Void, Never>?
    // Defer draft saves while a storage change holds the archive lock.
    @ObservationIgnored private var storageChangesInFlight = 0
    /// What kind of operation showed the notice. The next success of the same kind takes it away.
    enum NoticeSource { case capture, draftRestore, draftSave, list, pause }
    @ObservationIgnored private var noticeSource: NoticeSource?
    @ObservationIgnored private var deferredDrafts: [UUID: SavedSelection] = [:]

    private struct Capture: Sendable {
        let input: ImageImport.Input
        let version: HistoryClipboardVersion
        /// Its place in the list, above a text from the same copy.
        let date: Date
        /// When the copy was first seen. This tells whether it was made during a pause.
        let noticed: Date
        let promoteExisting: Bool
        let source: CopySource?
        let submittedAt: HistoryMoment
    }

    /// Copied files can be copied again, so quitting doesn't wait for the ones still in the queue.
    private final class Quitting: Sendable {
        private let requested = Atomic(false)
        var isRequested: Bool { requested.load(ordering: .relaxed) }
        func request() { requested.store(true, ordering: .relaxed) }
    }
    @ObservationIgnored private let quitting = Quitting()

    private enum Command: Sendable {
        case capture(Capture)
        case copyPicture(UUID, clipboardVersion: Int, at: Date, CheckedContinuation<Bool, any Error>)
        case pin(UUID, Double?, CheckedContinuation<Void, any Error>)
        case ignore(HistoryClipboardVersion)
        case drain(@Sendable () -> Void)
        case change(HistoryChangePlan, HistoryClipboardVersion, clipboardWasDelivered: Bool, HistoryMoment, keepingSavedLimit: Bool,
                    CheckedContinuation<HistoryChangeOutcome, any Error>)
        case pause(Bool, until: Date?, ifOverBy: Date?, HistoryClipboardVersion, UUID, CheckedContinuation<Void, any Error>)
        case refresh(keeping: (time: KeepTime, pins: [UUID: Double])?, CheckedContinuation<Void, any Error>)
        case repair(CheckedContinuation<Void, any Error>)
    }

    private enum Update: Sendable {
        case inserted(HistoryStore.Insertion)
        case pinned(UUID, Double?, evicted: Set<UUID>)
        /// Answers a request once the list shows what it changed.
        case finished(@Sendable () -> Void)
        case initial(HistoryStore.Snapshot)
        case changed(HistoryStore.Snapshot, HistoryChangeOutcome, CheckedContinuation<HistoryChangeOutcome, any Error>)
        case changeFailed(HistoryStore.Snapshot?, any Error, CheckedContinuation<HistoryChangeOutcome, any Error>)
        case paused(HistorySettings, HistoryClipboardVersion, UUID, CheckedContinuation<Void, any Error>)
        case repaired(HistoryStore.Snapshot, CheckedContinuation<Void, any Error>)
        case unavailable(any Error)
        case failure(String)
        case unreadable(URL, CopySource?)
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

    func start(captureClip: @escaping (NSPasteboard) -> ClipCapture? = { _ in nil },
               onClip: @escaping (ClipCapture, CopySource?) -> Void = { _, _ in }, newestClip: @escaping () -> Date? = { nil },
               currentSource: @escaping () -> CopySource? = { nil },
               isExcluded: @escaping () -> Bool = { false }, noticedCopies: UserDefaults? = nil,
               entriesChanged: @escaping () -> Void) {
        guard writer == nil else { return }
        self.noticedCopies = noticedCopies
        self.newestClip = newestClip
        // The clipboard counts from the start again after logging in, so a later copy could get the number of an old one.
        if let ignored = try? store.settings().ignoredClipboard, ignored != HistoryClipboardVersion(pasteboard) { try? store.ignore(nil) }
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
                        if let insertion = try await store.capture(decoded.image, at: capture.date, noticedAt: capture.noticed,
                                                                   promoteExisting: capture.promoteExisting,
                                                                   automaticClipboard: capture.version, submittedAt: capture.submittedAt,
                                                                   pixelsPerPoint: decoded.pixelsPerPoint, source: capture.source) {
                            output.yield(.inserted(insertion))
                        }
                    } catch is ImageImport.Failure {
                        // Still a file that was copied. An advertised clipboard image can disappear while being read. The file is
                        // judged in its turn, as a deletion queued after it ignores what is on the clipboard.
                        if case .file(let url) = capture.input, capture.promoteExisting,
                           store.accepts(capture.version, noticedAt: capture.noticed) {
                            output.yield(.unreadable(url, capture.source))
                        }
                    } catch {
                        output.yield(.failure("Couldn’t save the image in history. \(error.localizedDescription)"))
                    }
                case .copyPicture(let id, let version, let date, let completion):
                    do {
                        guard let png = try store.original(id),
                              await Self.writeImage(png, to: boardName, ifVersion: version) else {
                            completion.resume(returning: false)
                            continue
                        }
                        // The picture is on the clipboard, also if its new place can't be saved.
                        if let entry = try? store.promote(id, at: date) { output.yield(.inserted(HistoryStore.Insertion(entry: entry))) }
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
                case .change(let plan, let clipboard, let delivered, let date, let keepingLimit, let completion):
                    do {
                        let outcome = try store.apply(plan, clipboard: clipboard, clipboardWasDelivered: delivered, requestedAt: date,
                                                      keepingSavedLimit: keepingLimit)
                        output.yield(.changed(try await store.snapshot(), outcome, completion))
                    } catch { output.yield(.changeFailed(try? await store.snapshot(), error, completion)) }
                case .pause(let paused, let end, let date, let clipboard, let request, let completion):
                    do {
                        let settings = try store.setPaused(paused, until: end, ifOverBy: date, clipboard: clipboard)
                        output.yield(.paused(settings, clipboard, request, completion))
                    } catch { completion.resume(throwing: error) }
                case .refresh(let choice, let completion):
                    do {
                        if let choice { try store.setKeepTime(choice.time, keeping: choice.pins) }
                        output.yield(.initial(try await store.snapshot()))
                        output.yield(.finished { completion.resume() })
                    } catch { completion.resume(throwing: error) }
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
                case .changed(let index, let outcome, let completion):
                    publish(index)
                    search.reloadIndex()
                    entriesChanged()
                    await search.refreshStorageUsage()
                    completion.resume(returning: outcome)
                case .changeFailed(let index, let error, let completion):
                    if let index { publish(index); entriesChanged() }
                    search.reloadIndex()
                    await search.refreshStorageUsage()
                    completion.resume(throwing: error)
                case .paused(let settings, let clipboard, let request, let completion):
                    clearNotice(from: .pause)
                    if pauseRequest == request {
                        pauseRequest = nil
                        showPause(settings)
                        monitor?.paused = isPaused
                        // Not the number in the settings: if the user has resumed in another running copy, that is from back then.
                        monitor?.ignoredVersion = clipboard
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
                case .unreadable(let url, let source):
                    onClip(.files([url]), source)
                case .failure(let message):
                    if !needsRepair { show(message, from: .capture) }
                    if !isReady { entriesChanged() }
                }
            }
        }
        let launchVersion = pasteboard.changeCount
        // Nobody knows which app a picture copied while no Inkpluck ran came from, as for a text. One that was noticed before is
        // saved, such as picture files still waiting at quit or a picture copied while an update was installed.
        let lastNoticed = noticedCopy
        let sawLaunchCopy = lastNoticed == HistoryClipboardVersion(pasteboard, version: launchVersion)
        // After logging in again the clipboard counts from the start, so an old number could match a later copy.
        if lastNoticed != nil, !sawLaunchCopy { noticedCopy = nil }
        var lastVersion: Int?
        var lastDate = Date.distantPast
        let watcher = ClipboardMonitor(pasteboard: pasteboard, onImage: { [pasteboard] version, data, source, noticed in
            if version == launchVersion, !sawLaunchCopy { return }
            // Above the texts too, also one from this copy, as the list mixes them with the pictures by date.
            var date = HistoryStore.date(Date(), onTopOf: newestClip())
            if version == lastVersion, date <= lastDate {
                date = Date(timeIntervalSinceReferenceDate: lastDate.timeIntervalSinceReferenceDate.nextUp)
            }
            lastVersion = version
            lastDate = date
            let stamp = HistoryClipboardVersion(pasteboard, version: version)
            input.yield(.capture(Capture(input: data, version: stamp, date: date, noticed: noticed,
                                         promoteExisting: version != launchVersion, source: source, submittedAt: .now)))
        }, onCopy: { [weak self, pasteboard] skipped in
            // None of its pictures is saved, so none was skipped either.
            if pasteboard.changeCount == launchVersion, !sawLaunchCopy { return }
            self?.skippedFromLastCopy = skipped
        }, onAccessChange: { [weak self] access in self?.access = access },
           captureClip: {
            // Nobody knows which app a text copied before the launch came from, or whether it was deleted from the list since.
            $0.changeCount == launchVersion ? nil : captureClip($0)
        }, onClip: { [store, pasteboard] clip, source, version, noticed in
            if store.accepts(HistoryClipboardVersion(pasteboard, version: version), noticedAt: noticed) { onClip(clip, source) }
        }, onExcluded: { [pasteboard] version in
            input.yield(.ignore(HistoryClipboardVersion(pasteboard, version: version)))
        }, onNoticed: { [weak self, pasteboard] version in
            self?.noticedCopy = HistoryClipboardVersion(pasteboard, version: version)
        }, currentSource: currentSource, isExcluded: isExcluded)
        // Read the small preference record before the monitor's first synchronous check.
        // This also permits a launch immediately followed by Quit to flush a new clipboard image.
        do {
            let settings = try store.settings()
            watcher.paused = settings.isPaused
            watcher.ignoredVersion = settings.ignoredClipboard
            watcher.historyLimit = settings.limit
            showPause(settings)
            limit = settings.limit
        } catch {
            watcher.paused = true
            reportUnavailable(error, doing: "load capture preferences")
        }
        monitor = watcher
        watcher.start()
        // macOS may still have to prepare the document reader, which takes most of a minute the first time.
        readings.readiness.start()
    }

    /// Without preferences to keep it in, the last copy noticed on each clipboard is kept as long as the process runs.
    private static var noticedInThisProcess: [String: Data] = [:]

    /// The last copy noticed while Inkpluck ran, in the form the settings keep an ignored copy in.
    private var noticedCopy: HistoryClipboardVersion? {
        get {
            let saved = noticedCopies.map { $0.data(forKey: "noticedClipboard") } ?? Self.noticedInThisProcess[pasteboard.name.rawValue]
            return saved.flatMap { try? JSONDecoder().decode(HistoryClipboardVersion.self, from: $0) }
        }
        set {
            let saved = newValue.flatMap { try? JSONEncoder().encode($0) }
            if let noticedCopies {
                noticedCopies.set(saved, forKey: "noticedClipboard")
            } else {
                Self.noticedInThisProcess[pasteboard.name.rawValue] = saved
            }
        }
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

    /// Something asked for in the window has failed. The line about it stays until the window closes.
    func report(_ failure: String, from source: NoticeSource = .list) {
        // One that stays until a repair is more important.
        if notice == nil || noticeSource != nil { show(failure, from: source) }
    }

    func dismissReport() {
        clearNotice(from: .list)
        clearNotice(from: .pause)
    }

    private func clearNotice(from source: NoticeSource) {
        if noticeSource == source { show(nil) }
    }

    private func publish(_ snapshot: HistoryStore.Snapshot) {
        let removed = Set(entries.map(\.id)).subtracting(snapshot.entries.lazy.map(\.id))
        entries = snapshot.entries
        updateReaderAndSearchEntries()
        limit = snapshot.settings.limit
        keepTime = snapshot.settings.keepTime
        monitor?.historyLimit = limit
        let wasPaused = isPaused
        showPause(snapshot.settings)
        if pauseRequest == nil {
            monitor?.paused = isPaused
            monitor?.ignoredVersion = snapshot.settings.ignoredClipboard
            if wasPaused, !isPaused {
                // Another running copy has ended the pause, and the user may have deleted there what was copied since. So what is on
                // the clipboard now stays out, as when this copy ends one.
                monitor?.ignoredVersion = HistoryClipboardVersion(pasteboard)
                monitor?.checkNow()
            }
        }
        sizes = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.byteCount) })
        usedBytes = snapshot.usedBytes
        cleanupPending = snapshot.cleanupPending
        // A draft can be saved after the writer reads its snapshot but before the UI sees it.
        editedSizes = editedSizes.filter { id, edit in sizes[id] != nil && edit.savedAt > snapshot.sampledAt }
        for (id, edit) in editedSizes { updateSize(edit.bytes, for: id) }
        isReady = true
        onRemoval?(removed)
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
        // the actual IDs evicted on disk, independent of the list's older order.
        removeEntries(insertion.evicted)
        let entry = insertion.entry
        // A different running copy can clear a row after this writer has queued its thumbnail.
        guard let currentSize = try? store.currentSize(for: entry.id) else { return }
        updateSize(currentSize, for: entry.id)
        if let existing = entries.first(where: { $0.id == entry.id }), existing.date >= entry.date { return }
        let retainedCount = max(unpinnedCount, limit)
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        entries.sort { HistoryStore.isNewer(($0.date, $0.id), than: ($1.date, $1.id)) }
        // Another copy may have freed a slot or raised the limit. Overflow then
        // means the list is stale, not that its oldest row was evicted.
        if unpinnedCount > retainedCount, let indexed = try? store.indexedImageIDs() {
            removeEntries(Set(entries.lazy.map(\.id)).subtracting(indexed))
        }
    }

    /// How many images the limit counts.
    var unpinnedCount: Int { entries.count { $0.pin == nil } }
    /// How many pictures there are beyond the limit, so that new ones wait until the oldest are removed. A picture shown as
    /// unpinned before its unpin is saved doesn’t count, as in a full history the oldest picture goes with it.
    var picturesOverLimit: Int { max(0, unpinnedCount - unpinsUnderWay - limit) }
    var isOverLimit: Bool { picturesOverLimit > 0 }

    private func removeEntries(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        entries.removeAll { ids.contains($0.id) }
        for id in ids {
            usedBytes -= sizes.removeValue(forKey: id) ?? 0
            editedSizes.removeValue(forKey: id)
        }
        onRemoval?(ids)
    }

    func plan(_ change: HistoryChange) -> HistoryChangePlan {
        change.plan(for: entries.map(\.id), pinned: Set(entries.filter { $0.pin != nil }.map(\.id)))
    }

    func apply(_ plan: HistoryChangePlan, keepingSavedLimit: Bool = false) async throws -> HistoryChangeOutcome {
        storageChangesInFlight += 1
        defer {
            storageChangesInFlight -= 1
            if storageChangesInFlight == 0 { flushDeferredDrafts() }
        }
        // Queue any available batch before removal, then distinguish a delivered batch
        // from an owner that has claimed the pasteboard but not advertised its images yet.
        // An old image that was just copied again then has its new date before the old ones go.
        switch plan.change {
        case .remove, .expire: monitor?.checkNow()
        case .limit, .clear: break
        }
        let version = HistoryClipboardVersion(pasteboard)
        let delivered = monitor?.settled == version.version
        return try await send { .change(plan, version, clipboardWasDelivered: delivered, .now, keepingSavedLimit: keepingSavedLimit, $0) }
    }

    /// Without an end, a pause lasts until the user resumes.
    /// With `ifOverBy`, only a pause that ran out by then is ended.
    func setPaused(_ paused: Bool, until end: Date? = nil, ifOverBy date: Date? = nil) async throws {
        guard paused != isPaused || end != pausedUntil || pauseRequest != nil else { return }
        let request = UUID()
        pauseRequest = request
        let version = HistoryClipboardVersion(pasteboard)
        // Stop before any suspension so a copy made while the switch changes cannot slip in.
        monitor?.paused = true
        do {
            try await send { .pause(paused, until: end, ifOverBy: date, version, request, $0) }
        } catch {
            if pauseRequest == request {
                pauseRequest = nil
                monitor?.paused = isPaused
            }
            throw error
        }
    }

    /// Shows whether saving is paused, and ends a pause that has an end.
    private func showPause(_ settings: HistorySettings) {
        isPaused = settings.isPaused
        guard settings.pausedUntil != pausedUntil else { return }
        pausedUntil = settings.pausedUntil
        pauseEnd?.cancel()
        guard let end = pausedUntil else { return }
        pauseEnd = Task(name: "End the pause") { [weak self] in
            // It goes by the clock, as the Mac can sleep in between. What is copied before the end stays out, so this has to be
            // on time. If the end can't be saved, it tries again.
            while !Task.isCancelled, let self {
                if end <= .now, pauseRequest == nil { try? await setPaused(false, ifOverBy: .now) }
                try? await Task.sleep(for: .seconds(end > .now ? min(end.timeIntervalSinceNow, 1) : 1))
            }
        }
    }

    func setKeepTime(_ time: KeepTime) async throws {
        let pins = entries.reduce(into: [UUID: Double]()) { $0[$1.id] = $1.pin }
        try await send { .refresh(keeping: (time, pins), $0) }
    }

    func refresh() async throws { try await send { .refresh(keeping: nil, $0) } }

    /// The limit saved beside the pictures, which another running copy may have changed since they were read. While the index
    /// is the same file this only looks at its date, and it needs no main thread.
    @concurrent
    func savedLimit() async -> Int? { try? store.settings().limit }

    /// Rebuilds a damaged list of images from the files that are still saved.
    func repair() async throws {
        try await send { .repair($0) }
    }

    func checkClipboard() { monitor?.checkNow() }

    func pauseCaptureForUpdate(_ drained: @escaping @MainActor () -> Void) {
        // Leave unread clipboard images for next launch. Drain already accepted captures before checking the edited row.
        monitor?.suspendedForUpdate = true
        // A picture file on a disk that has stopped answering must not hold up the update, nor a quit while one waits to be
        // installed. So this waits ten seconds at most, as quitting does. It answers once: when the pictures are saved, or when
        // the time is up.
        let answered = Mutex(false)
        let notify: @Sendable () -> Void = {
            guard answered.withLock({ taken in defer { taken = true }; return !taken }) else { return }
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
        // It needs no main thread, which AppKit can keep busy then.
        Task { @concurrent in
            try? await Task.sleep(for: .seconds(10))
            notify()
        }
    }

    func resumeCaptureAfterUpdate() {
        monitor?.suspendedForUpdate = false
        monitor?.checkNow()
    }

    func requestAccess() { monitor?.requestAccess() }

    func stopCapturing() -> Task<Void, Never>? {
        flushDeferredDrafts()
        pauseEnd?.cancel()
        search.stop()
        if let monitor {
            monitor.checkNow()
            monitor.stop()
            quitting.request()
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
    private nonisolated static func writeImage(_ png: Data, to name: NSPasteboard.Name, ifVersion version: Int) async -> Bool {
        await withCheckedContinuation { completion in
            let loop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.common.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(loop, modes) {
                MainActor.assumeIsolated {
                    let item = NSPasteboardItem()
                    let board = NSPasteboard(name: name)
                    guard item.setData(png, forType: .png), item.setString("1", forType: ImageImport.historyCopyType),
                          board.changeCount == version else {
                        completion.resume(returning: false)
                        return
                    }
                    board.clearContents()
                    completion.resume(returning: board.writeObjects([item]))
                }
            }
            CFRunLoopWakeUp(loop)
        }
    }

    /// Puts the saved picture on the clipboard and moves it to the top, above the texts too. Returns false if it has left history,
    /// or if something else was copied meanwhile.
    func copyPicture(_ id: UUID) async throws -> Bool {
        monitor?.checkNow()
        let date = HistoryStore.date(Date(), onTopOf: newestClip())
        return try await send { .copyPicture(id, clipboardVersion: pasteboard.changeCount, at: date, $0) }
    }

    func setPin(_ pin: Double?, for id: UUID) async throws {
        let isUnpinning = pin == nil && entries.contains { $0.id == id && $0.pin != nil }
        if isUnpinning { unpinsUnderWay += 1 }
        defer { if isUnpinning { unpinsUnderWay -= 1 } }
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
    func savedText(of id: UUID) async -> String? { await store.savedText(of: id) }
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
            return try writeDraft(draft, for: id)
        } catch {
            show("Couldn’t save the selection. \(error.localizedDescription)", from: .draftSave)
            return false
        }
    }

    /// A saved reading changed an image's size. Writes made off the main thread can arrive out of order.
    private func recordSize(_ size: HistoryStore.DraftSize, for id: UUID) {
        if let newer = editedSizes[id], newer.savedAt > size.savedAt { return }
        editedSizes[id] = size
        if sizes[id] != nil { updateSize(size.bytes, for: id) }
    }

    private func writeDraft(_ draft: SavedSelection, for id: UUID) throws -> Bool {
        guard let size = try store.saveSelection(draft, for: id) else { return false }
        clearNotice(from: .draftSave)
        editedSizes[id] = size
        if sizes[id] != nil { updateSize(size.bytes, for: id) }
        return true
    }

    func checkpointForUpdate(_ draft: SavedSelection, for id: UUID) throws {
        guard storageChangesInFlight == 0 else { throw UpdateCheckpointError.changingHistory }
        _ = try writeDraft(draft, for: id)
    }

    private func flushDeferredDrafts() {
        for (id, draft) in deferredDrafts { persist(draft, for: id) }
        deferredDrafts.removeAll()
    }
}
