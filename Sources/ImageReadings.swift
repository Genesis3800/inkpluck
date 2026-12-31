import CoreGraphics
import Foundation
import os

/// Reads history images with the document reader, saves each result in the image's folder, and lets Live Text stand in
/// silently while the document reader is being prepared, when it is slow for an image someone is waiting for, or when it
/// fails. Nobody using the app can tell which reader was used.
///
/// Readings belong to this object, not to the panel, so closing the panel or switching images never throws one away, and
/// an image is never read twice at once.
@MainActor
final class ImageReadings {
    enum Update: Sendable, Equatable {
        /// Live Text's text. Copy All, the transcript and search work. Dragging, links and tables wait for the document reader.
        /// `final` says that no document reading is coming for now: it failed, timed out or the reader couldn't be prepared.
        case backup(String, final: Bool)
        /// The document reader's result. It may have no text.
        case document(TextReading)
        /// Both readers failed.
        case failed
    }

    /// The document reader's text for an image's search row.
    struct DocumentText: Sendable, Equatable {
        let text: String
        /// The row was saved together with the reading. If that failed, search saves it.
        let searchRowSaved: Bool
    }

    /// When the editor starts Live Text for an image someone is waiting for, and when it may show its text.
    static let backupStart: Double = 2
    static let backupShown: Double = 3
    /// A reading without a result after this long counts as failed. It may still finish later.
    static let readingLimit: Double = 120

    let readiness: ReaderReadiness
    /// The document reader's text arrived for an image, to replace its search text.
    var onDocumentText: ((UUID, DocumentText) -> Void)?
    /// A saved reading changed an image's size in Storage.
    var onSaved: ((UUID, HistoryStore.DraftSize) -> Void)?

    private let store: HistoryStore
    private let readers: TextReaders
    private let log = Logger(subsystem: "local.inkpluck.Inkpluck", category: "reading")
    private var jobs: [UUID: Job] = [:]
    /// Images whose finished reading was saved and then left memory. They open from the saved file, never read again.
    private var savedIDs: Set<UUID> = []
    /// Saves still being written. Saves of one image are written in order.
    private var saves: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var watches: [UUID: Watch] = [:]
    private var retained: Set<UUID>?
    /// Pages of the open PDF. Their readings are never saved and stay in memory until the PDF is closed.
    private var pages: Set<UUID> = []
    /// Images that have only Live Text's text because the document reader wasn't ready. Read again once it is.
    private var awaitingReader: [UUID] = []
    private var catchingUp: Task<Void, Never>?
    /// Images read before this launch's preparation was confirmed. If it turns out bad, they are read again.
    private var readBeforeConfirmation: [UUID] = []
    private var firstReadingDone = false
    private var repairsSeen = 0
    private var preparationsSeen = 0
    /// A preparation finished before the history was known. Its images are looked at once they are.
    private var unreadSearchPending = false

    /// Shared only by attempts at the same reading. A slow attempt retains the number even after
    /// the successful retry has been saved and its full result has left memory.
    private final class AttemptOrder {
        var latestSuccess = 0
    }

    private final class Job {
        let id: UUID
        let isPage: Bool
        let attempt: Int
        let order: AttemptOrder
        /// Only the size is kept. The picture belongs to the reading task, so it is freed once the reading ends.
        let width: Int, height: Int
        let started: Double
        var priority: TaskPriority
        var task: Task<Void, Never>?
        /// Marks the job failed after `readingLimit`. Cancelled when the result arrives.
        var timeout: Task<Void, Never>?
        /// Read with a preparation that turned out bad. The image is read again.
        var stale = false
        var outcome: Outcome?
        /// No result yet after `readingLimit`. The job counts as failed, but its result is still used if it arrives.
        var timedOut = false
        /// Panels following this image. They hear about a timeout and then still get a late result.
        var listeners: [UUID: (Outcome) -> Void] = [:]
        /// Background readers waiting once for a result or a timeout.
        var waiters: [CheckedContinuation<Outcome, Never>] = []

        init(id: UUID, isPage: Bool, pixels: CGImage, started: Double, priority: TaskPriority, retrying previous: Job?) {
            self.id = id
            self.isPage = isPage
            attempt = (previous?.attempt ?? 0) + 1
            order = previous?.order ?? AttemptOrder()
            width = pixels.width
            height = pixels.height
            self.started = started
            self.priority = priority
        }

        /// A running job is shared. One that failed or timed out is replaced when the image is opened again.
        var isReusable: Bool {
            guard !stale else { return false }
            guard let outcome else { return !timedOut }
            if case .document = outcome { return true }
            return false
        }
    }

    enum Outcome: Sendable {
        case document(TextReading)
        /// The document reader failed, timed out or found nothing where Live Text found text.
        case failed(liveText: String?)
    }

    private final class Watch {
        let token = UUID()
        let id: UUID
        let pixels: CGImage
        let opened: Double
        let handler: (Update) -> Void
        var liveText: String?
        var liveTextFailed = false
        var liveTextTask: Task<Void, Never>?
        var timers: [Task<Void, Never>] = []
        var shownBackup = false
        var reportedFailure = false
        var documentFailed = false
        /// The document reader's result arrived, or the panel left the image.
        var finished = false
        var reason: BackupReason?

        init(id: UUID, pixels: CGImage, opened: Double, handler: @escaping (Update) -> Void) {
            self.id = id
            self.pixels = pixels
            self.opened = opened
            self.handler = handler
        }
    }

    private enum BackupReason: String {
        case notReady = "not ready", tooSlow = "too slow", failed
    }

    init(store: HistoryStore, readers: TextReaders, readiness: ReaderReadiness) {
        self.store = store
        self.readers = readers
        self.readiness = readiness
        readiness.onChange = { [weak self] in self?.readinessChanged() }
    }

    // MARK: Saved readings

    /// The saved reading of an image, if it has a usable one. Reading the file takes a few milliseconds.
    func saved(_ id: UUID) async -> TextReading? {
        let store = store
        return await Self.load(id, from: store)
    }

    @concurrent private static func load(_ id: UUID, from store: HistoryStore) async -> TextReading? {
        if case .reading(let reading) = try? store.savedReading(for: id) { return reading }
        return nil
    }

    /// The saved reading of an image someone opens. Earlier builds saved an empty reading for black text on a see-through
    /// background, which they saw as black on black. Such a picture is read again, once in each launch. A reading with a
    /// link, as from a QR code alone, isn't empty.
    func saved(_ id: UUID, opening pixels: CGImage) async -> TextReading? {
        guard let reading = await saved(id) else { return nil }
        guard reading.lines.isEmpty, reading.links.isEmpty, !savedIDs.contains(id), await Self.isSeeThrough(pixels) else { return reading }
        return nil
    }

    @concurrent private static func isSeeThrough(_ pixels: CGImage) async -> Bool { pixels.hasSeeThroughPixels }

    /// A save already in flight goes first. The recovery can change only the matching table layout.
    func saveRecoveredTables(_ tables: [DocumentTable], replacing original: [DocumentTable], for id: UUID) async -> Bool {
        let store = store
        var saved = false
        await queueSave(for: id) { [weak self] in
            if let size = try? await store.saveRecoveredTables(tables, replacing: original, for: id) {
                saved = true
                self?.onSaved?(id, size)
            }
        }.value
        return saved
    }

    // MARK: The editor

    /// Starts sending what is known about an image to `handler` until `stopWatching` is called. Reading carries on
    /// afterwards, except for a page of a PDF.
    func watch(_ id: UUID, pixels: CGImage, isPage: Bool = false, handler: @escaping (Update) -> Void) {
        stopWatching(id)
        if isPage { pages.insert(id) }
        let watch = Watch(id: id, pixels: pixels, opened: readers.clock.now, handler: handler)
        watches[id] = watch
        readiness.imageOpened()
        guard savedIDs.contains(id) else {
            startReading(for: watch)
            return
        }
        // Its reading was saved, maybe just after the panel looked for the file. Load it rather than read the image again.
        watch.timers.append(Task { [weak self, weak watch] in
            let reading = await self?.saved(id)
            guard let self, let watch, !watch.finished else { return }
            if let reading {
                deliver(.document(reading), to: watch)
            } else {
                savedIDs.remove(id)
                startReading(for: watch)
            }
        })
    }

    /// Follows the image's document reading, or lets Live Text stand in at once while the reader isn't ready.
    private func startReading(for watch: Watch) {
        let id = watch.id
        if readiness.isReady {
            follow(job(for: id, pixels: watch.pixels), with: watch)
            hurry(jobs[id])
            // Start Live Text if the document reader hasn't finished after two seconds, and show its text from three.
            watch.timers.append(timer(after: Self.backupStart, for: watch) { [weak self] watch in
                guard let self, !watch.finished, watch.liveTextTask == nil else { return }
                watch.reason = .tooSlow
                startLiveText(for: watch)
            })
            watch.timers.append(timer(after: Self.backupShown, for: watch) { [weak self] watch in
                self?.showBackupIfPossible(watch)
            })
        } else {
            // While the document reader is being prepared, Live Text stands in at once.
            watch.reason = .notReady
            startLiveText(for: watch)
            if !awaitingReader.contains(id) { awaitingReader.append(id) }
            if let existing = jobs[id], existing.outcome == nil { follow(existing, with: watch) }
        }
    }

    func stopWatching(_ id: UUID) {
        guard let watch = watches.removeValue(forKey: id) else { return }
        end(watch)
        // Pages are read one after another. One that was left must not hold up the page someone is looking at.
        if pages.contains(id), let job = jobs[id], job.outcome == nil {
            jobs[id] = nil
            job.task?.cancel()
        }
    }

    /// Whether a page's reading is in memory.
    func hasReadPage(_ id: UUID) -> Bool { pages.contains(id) && jobs[id]?.outcome != nil }

    /// The PDF was closed. Its readings leave memory.
    func forgetPages() {
        for id in pages {
            stopWatching(id)
            jobs[id] = nil
        }
        pages = []
    }

    private func end(_ watch: Watch) {
        watch.finished = true
        watch.liveTextTask?.cancel()
        watch.timers.forEach { $0.cancel() }
        jobs[watch.id]?.listeners[watch.token] = nil
    }

    private func timer(after seconds: Double, for watch: Watch, _ action: @escaping (Watch) -> Void) -> Task<Void, Never> {
        let clock = readers.clock
        let elapsed = clock.now - watch.opened
        return Task { [weak watch] in
            try? await clock.sleep(seconds: max(0, seconds - elapsed))
            guard !Task.isCancelled, let watch, !watch.finished else { return }
            action(watch)
        }
    }

    /// A background reading of an image someone has opened runs at the editor's priority from now on.
    private func hurry(_ job: Job?) {
        guard let job, job.outcome == nil, job.priority.rawValue < TaskPriority.userInitiated.rawValue, let task = job.task else { return }
        job.priority = .userInitiated
        // Waiting for a task's value from a task of higher priority raises the waited-for task's priority.
        Task(priority: .userInitiated) { await task.value }
    }

    private func follow(_ job: Job, with watch: Watch) {
        if let outcome = job.outcome, !job.timedOut {
            deliver(outcome, to: watch)
            return
        }
        if job.timedOut { deliver(.failed(liveText: nil), to: watch) }
        job.listeners[watch.token] = { [weak self, weak watch] outcome in
            guard let self, let watch, !watch.finished else { return }
            deliver(outcome, to: watch)
        }
    }

    private func deliver(_ outcome: Outcome, to watch: Watch) {
        switch outcome {
        case .document(let reading):
            // The document reader's result always wins. The panel decides whether text under someone's hands stays.
            watch.finished = true
            watch.liveTextTask?.cancel()
            watch.timers.forEach { $0.cancel() }
            watch.handler(.document(reading))
        case .failed(let liveText):
            if let liveText, !liveText.isEmpty, watch.liveText == nil { watch.liveText = liveText }
            documentFailed(for: watch)
        }
    }

    private func documentFailed(for watch: Watch) {
        guard !watch.finished else { return }
        watch.documentFailed = true
        if watch.reason == nil || watch.reason == .tooSlow { watch.reason = .failed }
        if watch.liveText != nil {
            if watch.shownBackup, let text = watch.liveText { watch.handler(.backup(text, final: true)) }
            showBackup(watch)
        } else if watch.liveTextTask == nil, !watch.liveTextFailed {
            startLiveText(for: watch)
        } else if watch.liveTextFailed || readers.liveText == nil {
            reportFailure(watch)
        }
    }

    /// Both readers failed. A document reading that still finishes late replaces the error.
    private func reportFailure(_ watch: Watch) {
        guard !watch.finished, !watch.reportedFailure, !watch.shownBackup else { return }
        watch.reportedFailure = true
        watch.handler(.failed)
    }

    private func startLiveText(for watch: Watch) {
        guard let liveText = readers.liveText else {
            watch.liveTextFailed = true
            if watch.documentFailed { reportFailure(watch) }
            return
        }
        let pixels = watch.pixels, clock = readers.clock
        watch.liveTextTask = Task { [weak self, weak watch] in
            let text: String?
            // Live Text gets the same limit as the document reader, so a reading that never ends can't keep the image waiting.
            if case .finished(.success(let found)) = await Deadline.run(seconds: Self.readingLimit, clock: clock, { try await liveText(pixels) }) {
                text = found
            } else {
                text = nil
            }
            guard !Task.isCancelled, let self, let watch, !watch.finished else { return }
            if let text {
                watch.liveText = text
                if watch.documentFailed || watch.reason == .notReady { showBackup(watch) } else { showBackupIfPossible(watch) }
            } else {
                watch.liveTextFailed = true
                // Keep waiting while the document reader is being prepared or is still reading.
                if watch.documentFailed { reportFailure(watch) }
            }
        }
    }

    private func showBackupIfPossible(_ watch: Watch) {
        guard !watch.finished, watch.liveText != nil, readers.clock.now - watch.opened >= Self.backupShown - 0.001 else { return }
        showBackup(watch)
    }

    private func showBackup(_ watch: Watch) {
        guard !watch.finished, !watch.shownBackup, let text = watch.liveText else { return }
        watch.shownBackup = true
        let seconds = readers.clock.now - watch.opened
        log.notice("Live Text stood in (\(watch.reason?.rawValue ?? "failed", privacy: .public)) after \(seconds, format: .fixed(precision: 2), privacy: .public) s for a \(watch.pixels.width, privacy: .public) x \(watch.pixels.height, privacy: .public) image")
        watch.handler(.backup(text, final: watch.documentFailed))
    }

    // MARK: Background reading

    /// Text for an image's search row: from its saved reading, from the document reader, or from Live Text if that fails or
    /// the reader isn't ready. Returns nil if the image has left history.
    func searchText(for id: UUID) async throws -> String? {
        if let reading = await saved(id) { return reading.text }
        if savedIDs.contains(id) {
            // Saved while the file was being looked for, or the file has gone since.
            if let reading = await saved(id) { return reading.text }
            savedIDs.remove(id)
        }
        // A reading that is running or has just finished needs no picture.
        if readiness.isReady, let job = reusableJob(id) { return try await text(of: job, pixels: nil) }
        let store = store
        guard let pixels = try await Self.picture(id, from: store) else { return nil }
        // The editor cancels the search worker when it needs the reader. Don't start a background reading for it then.
        try Task.checkCancellation()
        if readiness.isReady { return try await text(of: job(for: id, pixels: pixels, priority: .utility), pixels: pixels) }
        // The document reader isn't ready. Index Live Text's text now and read the image again later.
        if !awaitingReader.contains(id) { awaitingReader.append(id) }
        return try await backupText(pixels, reason: .notReady)
    }

    /// The text of a document reading, or Live Text's if it fails.
    private func text(of job: Job, pixels: CGImage?) async throws -> String? {
        switch await wait(for: job) {
        case .document(let reading):
            // Its search row is saved with the reading. Waiting for it keeps search from saving the same text again.
            await saving(job.id)
            return reading.text
        case .failed(let liveText):
            if let liveText { return liveText }
            var picture = pixels
            if picture == nil { picture = try await Self.picture(job.id, from: store) }
            guard let picture else { return nil }
            return try await backupText(picture, reason: .failed)
        }
    }

    private func backupText(_ pixels: CGImage, reason: BackupReason) async throws -> String {
        guard let liveText = readers.liveText else { throw DocumentReadingError.unreadableImage }
        let start = readers.clock.now
        let text: String
        switch await Deadline.run(seconds: Self.readingLimit, clock: readers.clock, { try await liveText(pixels) }) {
        case .finished(let result): text = try result.get()
        case .timedOut: throw DocumentReadingError.unreadableImage
        }
        log.notice("Live Text stood in (\(reason.rawValue, privacy: .public)) after \(self.readers.clock.now - start, format: .fixed(precision: 2), privacy: .public) s for a \(pixels.width, privacy: .public) x \(pixels.height, privacy: .public) image in the background")
        return text
    }

    @concurrent private static func picture(_ id: UUID, from store: HistoryStore) async throws -> CGImage? {
        do { return try await store.image(for: id) } catch {
            if (try? store.indexedImageIDs().contains(id)) == false { return nil }
            throw error
        }
    }

    private func wait(for job: Job) async -> Outcome {
        if job.timedOut { return .failed(liveText: nil) }
        if let outcome = job.outcome { return outcome }
        return await withCheckedContinuation { job.waiters.append($0) }
    }

    // MARK: History

    /// Forget readings of images that have left history. An open image keeps its reading, which isn't saved, and is still
    /// read once the document reader is ready.
    func keep(_ ids: Set<UUID>) {
        retained = ids
        awaitingReader.removeAll { !ids.contains($0) && watches[$0] == nil }
        readBeforeConfirmation.removeAll { !ids.contains($0) }
        savedIDs.formIntersection(ids)
        for (id, job) in jobs where !ids.contains(id) && !job.isPage && watches[id] == nil && job.outcome != nil { jobs[id] = nil }
        if unreadSearchPending {
            unreadSearchPending = false
            findUnreadImages()
        }
    }

    // MARK: Jobs

    private func reusableJob(_ id: UUID) -> Job? {
        guard let job = jobs[id], job.isReusable else { return nil }
        return job
    }

    private func job(for id: UUID, pixels: CGImage, priority: TaskPriority = .userInitiated) -> Job {
        if let existing = reusableJob(id) { return existing }
        // The caller found no usable saved reading, or knows it is stale.
        savedIDs.remove(id)
        let job = Job(id: id, isPage: pages.contains(id), pixels: pixels, started: readers.clock.now, priority: priority,
                      retrying: jobs[id])
        jobs[id] = job
        let read = readers.document, liveText = readers.liveText, store = store, clock = readers.clock
        job.task = Task(priority: priority) { [weak self] in
            let outcome = await Self.run(read: read, liveText: liveText, clock: clock, pixels: pixels)
            guard let self else { return }
            finish(job, with: outcome, store: store)
        }
        job.timeout = Task { [weak self, weak job] in
            guard let clock = self?.readers.clock else { return }
            try? await clock.sleep(seconds: Self.readingLimit)
            guard !Task.isCancelled, let self, let job, job.outcome == nil else { return }
            job.timedOut = true
            log.error("The document reader had no result after \(Int(Self.readingLimit), privacy: .public) s for a \(job.width, privacy: .public) x \(job.height, privacy: .public) image")
            let failed = Outcome.failed(liveText: nil)
            for listener in job.listeners.values { listener(failed) }
            let waiters = job.waiters
            job.waiters = []
            for waiter in waiters { waiter.resume(returning: failed) }
        }
        return job
    }

    /// Reads with the document reader. An empty result is checked with Live Text: if it finds text, the reading failed. If
    /// Live Text can't tell, the document reader's answer stands and the image has no text.
    @concurrent
    private static func run(read: @escaping @Sendable (CGImage) async throws -> TextReading,
                            liveText: (@Sendable (CGImage) async throws -> String)?, clock: any ReadingClock,
                            pixels: CGImage) async -> Outcome {
        do {
            let reading = try await read(pixels)
            guard reading.lines.isEmpty, reading.text.isEmpty else { return .document(reading) }
            guard let liveText,
                  case .finished(.success(let text)) = await Deadline.run(seconds: readingLimit, clock: clock, { try await liveText(pixels) })
            else { return .document(reading) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .document(reading) : .failed(liveText: text)
        } catch {
            return .failed(liveText: nil)
        }
    }

    private func finish(_ job: Job, with outcome: Outcome, store: HistoryStore) {
        job.timeout?.cancel()
        // The time of a page that was left says nothing, as its reading stopped early.
        if !firstReadingDone, !job.isPage || jobs[job.id] === job {
            firstReadingDone = true
            readiness.noteFirstUse(seconds: readers.clock.now - job.started)
        }
        let superseded = job.attempt < job.order.latestSuccess
        if case .document = outcome, !superseded {
            job.order.latestSuccess = job.attempt
            // While a new preparation is being checked, its readings may be bad. Read them again if it was.
            if readiness.isPreparing { readBeforeConfirmation.append(job.id) }
            awaitingReader.removeAll { $0 == job.id }
        }
        job.outcome = outcome
        job.timedOut = job.timedOut && !job.isReusable
        let listeners = job.listeners, waiters = job.waiters
        job.listeners = [:]
        job.waiters = []
        // Timed-out waiters have already resumed. Also finish any remaining waiter on a superseded
        // attempt without returning stale text to the indexer.
        if superseded {
            for waiter in waiters { waiter.resume(returning: .failed(liveText: nil)) }
            return
        }
        // The panel hears about the result before it is saved, which takes a few milliseconds more.
        for listener in listeners.values { listener(outcome) }
        for waiter in waiters { waiter.resume(returning: outcome) }
        // A late success is useful while a retry is pending or has failed.
        if case .document = outcome, let watch = watches[job.id], !watch.finished, jobs[job.id] !== job {
            deliver(outcome, to: watch)
        }
        guard case .document(let reading) = outcome, !job.isPage else { return }
        let id = job.id
        queueSave(for: id) { [weak self] in
            // Save only while the image is still in history. A reading that arrives after the image was deleted is dropped.
            let saved = await Self.save(reading, for: id, in: store, withSearchRow: true)
            guard let self else { return }
            if let size = saved.size { onSaved?(id, size) }
            onDocumentText?(id, DocumentText(text: reading.text, searchRowSaved: saved.searchRow))
            // The saved file stands in for the result from now on. One that couldn't be saved stays in memory.
            if saved.size != nil, jobs[id] === job, !job.stale, job.listeners.isEmpty, job.waiters.isEmpty {
                jobs[id] = nil
                savedIDs.insert(id)
            }
        }
    }

    /// Runs `save` once the image's earlier saves are written.
    @discardableResult
    private func queueSave(for id: UUID, _ save: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let earlier = saves[id]?.task
        let token = UUID()
        let task = Task { [weak self] in
            await earlier?.value
            await save()
            if self?.saves[id]?.token == token { self?.saves[id] = nil }
        }
        saves[id] = (token, task)
        return task
    }

    /// Waits until the image's saves are written.
    private func saving(_ id: UUID) async {
        while let save = saves[id] { await save.task.value }
    }

    /// Saves a reading and, with `withSearchRow`, the image's search row first, so a saved reading always comes with its
    /// text in search, also when the app quits right after.
    @concurrent private static func save(_ reading: TextReading, for id: UUID, in store: HistoryStore,
                                         withSearchRow: Bool) async -> (size: HistoryStore.DraftSize?, searchRow: Bool) {
        let searchRow = withSearchRow && (try? store.saveNormalizedTranscript(TranscriptIndex.normalize(reading.text), for: id,
                                                                              replacing: true)) != nil
        return ((try? store.saveReading(reading, for: id)) ?? nil, searchRow)
    }

    // MARK: Readiness

    private func readinessChanged() {
        if !readiness.isReady, !readiness.isPreparing {
            // The reader couldn't be prepared. Until it is tried again, Live Text's text is all there is.
            for watch in watches.values where watch.reason == .notReady { documentFailed(for: watch) }
            return
        }
        guard readiness.isReady, !readiness.isPreparing else { return }
        // Images read while a preparation that turned out bad was in use are read again, like those that only have Live
        // Text's text.
        if readiness.repairs > repairsSeen {
            repairsSeen = readiness.repairs
            for id in readBeforeConfirmation {
                // Its finished reading can't be reused: the image is read again and the new result replaces the saved one.
                jobs[id]?.stale = true
                savedIDs.remove(id)
                if !awaitingReader.contains(id) { awaitingReader.append(id) }
            }
        }
        readBeforeConfirmation = []
        if readiness.preparations > preparationsSeen {
            preparationsSeen = readiness.preparations
            findUnreadImages()
        }
        catchUp()
    }

    /// An image that got Live Text's text because the reader wasn't ready has a search row but no saved reading. If the app
    /// quit before the reader was ready, nothing else remembers it. After each preparation, every such image is read once in
    /// the background. An image whose reading failed looks the same, which is why this waits for a preparation. A search row
    /// that kept Live Text's text next to a saved reading, as earlier builds could leave it, gets the reading's text.
    private func findUnreadImages() {
        guard let ids = retained else {
            unreadSearchPending = true
            return
        }
        let store = store
        // Images being read or saved now get their row with the new reading.
        let busy = Set(jobs.keys).union(saves.keys).union(awaitingReader)
        Task(priority: .utility) { [weak self] in
            let found = await Self.unread(among: ids, repairingRowsExcept: busy, in: store)
            guard let self else { return }
            for id in found.unread where retained?.contains(id) == true && jobs[id] == nil && !savedIDs.contains(id) {
                if !awaitingReader.contains(id) { awaitingReader.append(id) }
            }
            for (id, text) in found.repaired where retained?.contains(id) == true {
                onDocumentText?(id, DocumentText(text: text, searchRowSaved: true))
            }
            catchUp()
        }
    }

    @concurrent private static func unread(among ids: Set<UUID>, repairingRowsExcept busy: Set<UUID>,
                                           in store: HistoryStore) async -> (unread: [UUID], repaired: [(UUID, String)]) {
        guard let indexed = try? store.indexedTranscriptIDs() else { return ([], []) }
        var unread: [UUID] = [], repaired: [(UUID, String)] = []
        for id in ids.intersection(indexed) {
            switch try? store.savedReading(for: id) {
            case .reading(let reading)?:
                guard !busy.contains(id) else { continue }
                // A row that already holds this text is left as it is.
                switch try? store.saveNormalizedTranscript(TranscriptIndex.normalize(reading.text), for: id, replacing: true) {
                case .replaced?, .inserted?: repaired.append((id, reading.text))
                case .existing?, .removed?, nil: break
                }
            case .newer?: break
            case .unusable?, nil: unread.append(id)
            }
        }
        return (unread, repaired)
    }

    /// Reads the images that only have Live Text's text, starting with the open one.
    private func catchUp() {
        guard catchingUp == nil, readiness.isReady, !awaitingReader.isEmpty else { return }
        catchingUp = Task { [weak self] in
            while let self, readiness.isReady, let id = nextAwaiting() {
                awaitingReader.removeAll { $0 == id }
                if let watch = watches[id] {
                    let job = job(for: id, pixels: watch.pixels)
                    follow(job, with: watch)
                    hurry(job)
                    _ = await wait(for: job)
                } else if retained?.contains(id) != false, !savedIDs.contains(id) {
                    if let job = reusableJob(id) {
                        _ = await wait(for: job)
                    } else if let pixels = try? await Self.picture(id, from: store), !savedIDs.contains(id) {
                        _ = await wait(for: job(for: id, pixels: pixels, priority: .utility))
                    }
                }
            }
            self?.catchingUp = nil
        }
    }

    private func nextAwaiting() -> UUID? {
        awaitingReader.first { watches[$0] != nil } ?? awaitingReader.first
    }
}
