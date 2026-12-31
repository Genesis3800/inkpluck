import AppKit
import Observation
import Synchronization

/// The copied texts, links, colours and files, newest first. Pictures stay in ImageHistory.
@MainActor
@Observable
class ClipHistory {
    private(set) var clips: [Clip] = []
    private(set) var notice: String?
    private(set) var usedBytes: Int64 = 0
    /// Whether there are also clips or files that this version can't read. The list doesn't show them.
    private(set) var hasUnreadable = false
    private(set) var isReady = false
    /// The clip whose text is being edited in the window. The limit doesn't take it meanwhile.
    @ObservationIgnored var editing: UUID?

    private let store: ClipStore
    /// Goes up with every change, for searches under way.
    @ObservationIgnored private var revision = 0
    /// Clips whose files Inkpluck is still taking lasting access to. Quitting looks at them without the main thread.
    @ObservationIgnored private nonisolated let filesInProgress = Mutex<[UUID: Task<Void, Never>]>([:])
    /// Clips whose files didn't answer in time when they were last looked at, as when a disk or a server has stopped answering.
    /// They may still be there.
    @ObservationIgnored private(set) var unanswered: Set<UUID> = []
    /// The files of a clip in `unanswered` have answered a later look.
    @ObservationIgnored var answeredAgain: (UUID) -> Void = { _ in }

    init(store: ClipStore) { self.store = store }

    /// Reads the saved clips.
    func start() { publish("open the saved copies") { try store.load() } }

    private func publish(_ task: String, _ change: () throws -> ClipStore.Snapshot) {
        do {
            let snapshot = try change()
            clips = snapshot.clips
            usedBytes = snapshot.usedBytes
            hasUnreadable = snapshot.hasUnreadable
            revision += 1
            isReady = true
            notice = nil
        } catch {
            notice = "Couldn’t \(task). \(error.localizedDescription)"
        }
    }

    /// Saves what was copied. The same thing copied again moves to the top instead of appearing twice. Beyond `limit` the
    /// oldest clip that isn't pinned goes, but no more than the copy adds. A longer list waits for Settings.
    func add(_ capture: ClipCapture, from source: CopySource? = nil, at date: Date, limit: Int) {
        publish("save what you copied") {
            let (id, snapshot) = try store.add(capture, from: source, at: date, limit: limit, sparing: editing)
            if case .files(let urls) = capture { keepAccess(to: urls, for: id) }
            return snapshot
        }
    }

    /// The row is there already. The rest can wait for a slow disk.
    private func keepAccess(to urls: [URL], for id: UUID) {
        filesInProgress.withLock { tasks in
            tasks[id]?.cancel()
            tasks[id] = Task(name: "Keep access to copied files") { @concurrent [store] in
                // If this fails the clip still has the files' paths.
                try? await store.keepAccess(to: urls, for: id)
                // The same files copied again have a task of their own.
                self.filesInProgress.withLock { if !Task.isCancelled { $0[id] = nil } }
                // Nobody waits for a folder's size.
                Task(name: "Measure copied folders", priority: .utility) {
                    await self.refresh()
                    if store.measureFolders(of: urls, for: id) { await self.refresh() }
                }
            }
        }
    }

    /// Changes made off the main thread are read again here, as they can arrive in any order.
    func refresh() { publish("open the saved copies") { try store.snapshot() } }

    /// Puts a clip back on the clipboard. Returns false if it can't, as when its file is missing or doesn't answer in time.
    func copy(_ id: UUID, plain: Bool, to pasteboard: NSPasteboard) async -> Bool {
        guard let kind = clips.first(where: { $0.id == id })?.kind else { return false }
        if kind == .files {
            let version = pasteboard.changeCount
            let urls = await fileStates(of: id)?.compactMap(\.url) ?? []
            // Something newer may have been copied while a slow disk answered.
            guard !urls.isEmpty, pasteboard.changeCount == version else { return false }
            // The app that pastes gets the access that Inkpluck has while it writes.
            let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
            pasteboard.clearContents()
            return pasteboard.writeObjects(urls as [NSURL])
        }
        guard let item = pasteboardItem(for: id, plain: plain) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    /// A text, link or colour as other apps receive it, by pasting or dragging. Nil for files.
    func pasteboardItem(for id: UUID, plain: Bool = false) -> NSPasteboardItem? {
        guard let contents = try? store.contents(of: id), let text = contents.text else { return nil }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        guard !plain else { return item }
        if let rtf = contents.rtf { item.setData(rtf, forType: .rtf) }
        if let html = contents.html { item.setData(html, forType: .html) }
        if contents.clip.kind == .link, let address = ClipKind.webAddress(text) { item.setString(address.absoluteString, forType: .URL) }
        return item
    }

    /// The whole text, or nil for files.
    func text(of id: UUID) -> String? {
        try? store.contents(of: id).text
    }

    /// The same, off the main thread. A search reads the texts of rows on view again at each letter, and a text can be many
    /// megabytes.
    @concurrent
    func loadText(of id: UUID) async -> String? {
        try? store.contents(of: id).text
    }

    /// Replaces a clip's text, without formatting.
    func edit(_ id: UUID, text: String) {
        guard !Clip.title(of: text).isEmpty else { return }
        publish("save the text") {
            try store.update(id) { contents in
                guard let old = contents.text, old != text else { return }
                (contents.text, contents.rtf, contents.html) = (text, nil, nil)
            }
        }
    }

    /// An unpin that leaves one clip more than `limit` takes the oldest one that isn't pinned with it, but not `spared`. A longer
    /// list waits for Settings.
    func setPin(_ pin: Double?, for id: UUID, limit: Int? = nil, sparing spared: UUID? = nil) {
        publish(pin == nil ? "unpin the item" : "pin the item") { try store.setPin(pin, for: id, limit: limit, sparing: spared) }
    }

    func remove(_ ids: Set<UUID>) { publish("delete the item") { try store.remove(ids) } }

    /// Removes the clips that aren't pinned and were last copied before `cutoff`, as the disk has them, not as this list does.
    func removeOld(before cutoff: Date) { publish("delete the old items") { try store.removeOld(before: cutoff) } }

    func removeAll() { publish("delete the items") { try store.removeAll() } }

    /// For Clear Everything, which removes the texts only once the pictures are gone: the clips last copied up to `newest`, the
    /// newest one when the user answered, also pinned ones. A clip copied since stays.
    func removeAll(upTo newest: Date?) { publish("delete the items") { try store.removeAll(upTo: newest) } }

    /// Applies a lower limit at once. Pinned clips stay.
    func trim(to limit: Int) { publish("remove the oldest items") { try store.trim(to: limit) } }

    /// The clips whose whole text or file names contain the query, which TranscriptIndex.normalize has prepared.
    func matches(_ normalizedQuery: String) async -> Set<UUID> {
        guard !normalizedQuery.isEmpty else { return [] }
        while true {
            let searched = revision
            let found = await store.matches(normalizedQuery)
            // A clip that has just been added or edited may not have been searched.
            if revision == searched || Task.isCancelled { return found }
        }
    }

    /// The clip's files as they are now, in order, or only the first `count` of them. Finding them can touch the disk, so it
    /// happens off the main thread. Nil when the files stop answering, as then nothing is known about them: they aren't missing
    /// for that.
    func fileStates(of id: UUID, first count: Int = .max) async -> [FileState]? {
        let bookmarks = filesInProgress.withLock { $0[id] }
        let found = await store.whileFilesAnswer { [store] in
            // A path alone doesn't give access, so a clip that was just copied has to wait for its bookmarks.
            await bookmarks?.value
            return await store.fileStates(of: id, first: count)
        }
        guard let found else {
            unanswered.insert(id)
            return nil
        }
        if unanswered.remove(id) != nil { answeredAgain(id) }
        if found.haveChanged { refresh() }
        return found.states
    }

    /// Waits for saves still on their way, for quitting. AppKit can keep the main thread busy then, so this does without it.
    @concurrent
    func finish() async {
        // A disk that doesn't answer must not keep Inkpluck from quitting.
        let deadline = ContinuousClock.now + .seconds(3)
        while filesInProgress.withLock({ !$0.isEmpty }), .now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
