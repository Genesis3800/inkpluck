import Foundation
import Observation

/// Disk reads and substring scans stay off the UI actor. The sidebar only retains image IDs.
private actor SearchDatabase {
    let store: HistoryStore

    init(_ store: HistoryStore) { self.store = store }

    func indexedIDs() throws -> Set<UUID> { try store.indexedTranscriptIDs() }
    func matches(_ query: String) throws -> Set<UUID> {
        try Task.checkCancellation()
        return try store.searchTranscriptIDs(query)
    }
    func usage() throws -> (bytes: Int64, inode: UInt64?, sampled: ContinuousClock.Instant) {
        let file = try store.transcriptIndexFile()
        return (file.bytes, file.inode, .now)
    }

    func save(_ transcript: String, for id: UUID, query: String, replacing: Bool = false) throws -> (saved: Bool, matches: Bool) {
        try Task.checkCancellation()
        let text = TranscriptIndex.normalize(transcript)
        switch try store.saveNormalizedTranscript(text, for: id, replacing: replacing) {
        case .inserted, .replaced:
            return (true, !query.isEmpty && text.range(of: query, options: .literal) != nil)
        case .existing:
            // A second running copy may have indexed another valid OCR reading first.
            let matches = try !query.isEmpty && store.searchTranscriptIDs(query).contains(id)
            return (true, matches)
        case .removed:
            return (false, false)
        }
    }
}

@MainActor @Observable
final class HistorySearch {
    var query = "" {
        didSet {
            let normalized = TranscriptIndex.normalize(query)
            guard normalized != term else { return }
            let starting = !isFiltering
            term = normalized
            matches = []
            lookup()
            if starting, !failed.isEmpty {
                // A single failed reading must not hide an image from every later search.
                failed = []
                startWorker()
            }
            if indexUnavailable {
                indexUnavailable = false
                startWorker()
            }
        }
    }
    private var term = ""
    var isFiltering: Bool { !term.isEmpty }
    private(set) var matches: Set<UUID> = []
    private(set) var isSearching = false
    private(set) var indexingID: UUID?
    private(set) var totalCount = 0
    private var indexed: Set<UUID> = []
    private var failed: Set<UUID> = []
    var indexedCount: Int { indexed.count }
    var failedCount: Int { failed.count }
    private var indexUnavailable = false
    private var queryUnavailable = false
    var errorMessage: String? {
        (indexUnavailable || queryUnavailable) ? "Couldn’t read the search index." : nil
    }
    private(set) var storageBytes: Int64 = 0

    private let database: SearchDatabase
    /// Text for an image's search row, or nil if the image has left history. It comes from the saved reading, the document
    /// reader, or Live Text when that stands in.
    private let readText: (UUID) async throws -> String?
    @ObservationIgnored private var ordered: [UUID] = []
    @ObservationIgnored private var retained: Set<UUID> = []
    @ObservationIgnored private var receivedEntries = false
    @ObservationIgnored private var supplied: [UUID: String] = [:]
    /// The document reader's text for images whose row may hold Live Text's, when saving it with the reading failed. It stays
    /// until it is saved. One that failed waits for the next search, so a database that keeps failing isn't tried in a loop.
    @ObservationIgnored private var replacements: [UUID: String] = [:]
    /// Whether the IDs already in the search index have been read.
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var editorBusy = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var queryTask: Task<Void, Never>?
    @ObservationIgnored private var usageSample = ContinuousClock.Instant.now
    @ObservationIgnored private var indexInode: UInt64?

    init(store: HistoryStore, readText: @escaping (UUID) async throws -> String?) {
        self.readText = readText
        database = SearchDatabase(store)
    }

    func updateEntries(_ ids: [UUID]) {
        guard !stopped, !receivedEntries || ids != ordered else { return }
        receivedEntries = true
        ordered = ids
        retained = Set(ids)
        totalCount = ids.count
        indexed.formIntersection(retained)
        failed.formIntersection(retained)
        matches.formIntersection(retained)
        supplied = supplied.filter { retained.contains($0.key) }
        replacements = replacements.filter { retained.contains($0.key) }
        if let indexingID, !retained.contains(indexingID) { worker?.cancel() }
        startWorker()
    }

    func reloadIndex() {
        loaded = false
        indexUnavailable = false
        worker?.cancel()
        startWorker()
    }

    private func rebuildAfterReset() {
        // The cache was deleted even if the request that discovered corruption was superseded.
        queryTask?.cancel()
        isSearching = false
        indexed = []
        failed = []
        matches = []
        reloadIndex()
    }

    /// The editor needs the reader while it loads an image, so the search worker gives way. If the worker is reading the image
    /// being opened, it carries on: the editor follows that reading, which started before the editor had its own picture.
    func prioritizeEditor(_ busy: Bool, opening id: UUID? = nil) {
        editorBusy = busy
        if !busy {
            startWorker()
        } else if id == nil || indexingID != id {
            worker?.cancel()
        }
    }

    /// Text the editor already has for an image without a search row, such as Live Text's while it stands in.
    func supplyText(_ transcript: String, for id: UUID) {
        guard !stopped, retained.contains(id), !indexed.contains(id), replacements[id] == nil else { return }
        supplied[id] = transcript
        failed.remove(id)
        startWorker()
    }

    /// The document reader's text replaces whatever the row held, and an open search follows the change. The row is normally
    /// saved together with the reading already. If that failed, it is saved here.
    func replaceText(_ text: ImageReadings.DocumentText, for id: UUID) {
        guard !stopped, retained.contains(id) else { return }
        supplied[id] = nil
        failed.remove(id)
        guard text.searchRowSaved else {
            replacements[id] = text.text
            startWorker()
            return
        }
        replacements[id] = nil
        indexed.insert(id)
        if isFiltering {
            // The new text may no longer match. Ask again, so a stale hit can't come back.
            matches.remove(id)
            lookup()
        }
        Task { await refreshStorageUsage() }
    }

    func stop() {
        stopped = true
        worker?.cancel()
        queryTask?.cancel()
        supplied.removeAll()
        replacements.removeAll()
    }

    func refreshStorageUsage() async {
        guard let sample = try? await database.usage(), sample.sampled >= usageSample else { return }
        let replaced = indexInode != nil && indexInode != sample.inode
        indexInode = sample.inode
        usageSample = sample.sampled
        storageBytes = sample.bytes
        // Eviction can discover and discard a damaged database before a search reads it.
        if replaced { rebuildAfterReset() }
    }

    private func lookup() {
        queryTask?.cancel()
        queryUnavailable = false
        guard !stopped, isFiltering else { isSearching = false; return }
        isSearching = true
        let query = term
        queryTask = Task(name: "Find matching screenshots") {
            do {
                let hits = try await database.matches(query)
                try Task.checkCancellation()
                // An OCR write can publish a new match while this query is returning.
                matches.formUnion(hits.intersection(retained))
            } catch is TranscriptIndex.CacheReset {
                rebuildAfterReset()
                return
            } catch {
                guard !Task.isCancelled else { return }
                queryUnavailable = true
            }
            isSearching = false
        }
    }

    private var nextID: UUID? {
        // The editor has already done the expensive work for these images.
        replacements.keys.first { !failed.contains($0) } ?? supplied.keys.first ?? ordered.first { !indexed.contains($0) && !failed.contains($0) }
    }

    private func startWorker() {
        guard receivedEntries, !stopped, !editorBusy, worker == nil, !indexUnavailable,
              !loaded || nextID != nil else { return }
        worker = Task(name: "Index screenshot history", priority: .utility) {
            defer {
                indexingID = nil
                worker = nil
                // The editor may have finished while cancellation was in flight.
                startWorker()
            }
            if !loaded {
                do {
                    try await loadIndexedIDs()
                } catch is TranscriptIndex.CacheReset {
                    rebuildAfterReset()
                    return
                } catch {
                    if !Task.isCancelled { indexUnavailable = true }
                    return
                }
            }
            while !Task.isCancelled, !editorBusy, let id = nextID {
                do {
                    try await index(id)
                } catch is TranscriptIndex.CacheReset {
                    rebuildAfterReset()
                    return
                } catch {
                    if !Task.isCancelled, retained.contains(id) { failed.insert(id) }
                }
            }
        }
    }

    private func loadIndexedIDs() async throws {
        let existing = try await database.indexedIDs()
        try Task.checkCancellation()
        indexed = existing.intersection(retained)
        matches.formIntersection(indexed)
        failed.subtract(indexed)
        supplied = supplied.filter { !indexed.contains($0.key) }
        loaded = true
        if isFiltering { lookup() }
        await refreshStorageUsage()
    }

    private func index(_ id: UUID) async throws {
        var transcript: String
        var replacing = false
        if let replacement = replacements[id] {
            transcript = replacement
            replacing = true
        } else if let original = supplied.removeValue(forKey: id) {
            transcript = original
        } else {
            indexingID = id
            defer { indexingID = nil }
            // The image left history. Marking it keeps the worker from picking it again before the entry list catches up.
            guard let text = try await readText(id) else { failed.insert(id); return }
            // The document reader read it meanwhile and saved its row with the reading.
            if indexed.contains(id), replacements[id] == nil { return }
            transcript = text
            if let replacement = replacements[id] {
                // Saving the row with the reading failed. Save the document reader's text once, in place of anything older.
                transcript = replacement
                replacing = true
            }
        }
        try Task.checkCancellation()
        let query = term
        let write = try await database.save(transcript, for: id, query: query, replacing: replacing)
        if replacing, replacements[id] == transcript { replacements[id] = nil }
        guard retained.contains(id) else { return }
        guard write.saved else { failed.insert(id); return }
        supplied.removeValue(forKey: id)
        indexed.insert(id)
        if query != term || (replacing && !query.isEmpty) {
            // Replaced text may no longer match. Ask again, so a stale hit can't come back.
            if replacing { matches.remove(id) }
            lookup()
        } else if write.matches {
            matches.insert(id)
        }
        await refreshStorageUsage()
    }
}
