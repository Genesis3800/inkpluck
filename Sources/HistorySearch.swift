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

    func save(_ transcript: String, for id: UUID, query: String) throws -> (saved: Bool, matches: Bool) {
        try Task.checkCancellation()
        let text = TranscriptIndex.normalize(transcript)
        switch try store.saveNormalizedTranscript(text, for: id) {
        case .inserted:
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

    private let store: HistoryStore
    private let database: SearchDatabase
    @ObservationIgnored private var ordered: [UUID] = []
    @ObservationIgnored private var retained: Set<UUID> = []
    @ObservationIgnored private var receivedEntries = false
    @ObservationIgnored private var supplied: [UUID: String] = [:]
    // The editor needs the same text. Keep it so opening an indexed screenshot does not read it again.
    @ObservationIgnored private var originals: [UUID: String] = [:]
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var editorBusy = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var queryTask: Task<Void, Never>?
    @ObservationIgnored private var usageSample = ContinuousClock.Instant.now
    @ObservationIgnored private var indexInode: UInt64?

    init(store: HistoryStore) {
        self.store = store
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
        originals = originals.filter { retained.contains($0.key) }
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

    func prioritizeEditor(_ busy: Bool) {
        editorBusy = busy
        if busy { worker?.cancel() } else { startWorker() }
    }

    func original(for id: UUID) -> String? { originals[id] }

    func offerOriginal(_ transcript: String, for id: UUID) {
        guard !stopped, retained.contains(id) else { return }
        originals[id] = transcript
        guard !indexed.contains(id) else { return }
        supplied[id] = transcript
        failed.remove(id)
        startWorker()
    }

    func stop() {
        stopped = true
        worker?.cancel()
        queryTask?.cancel()
        supplied.removeAll()
        originals.removeAll()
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
        supplied.keys.first ?? ordered.first { !indexed.contains($0) && !failed.contains($0) }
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
            while !Task.isCancelled, let id = nextID {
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
        let transcript: String
        if let original = supplied.removeValue(forKey: id) {
            transcript = original
        } else {
            indexingID = id
            defer { indexingID = nil }
            transcript = try await Self.readTranscript(id, from: store)
            if retained.contains(id), !stopped { originals[id] = transcript }
        }
        try Task.checkCancellation()
        let query = term
        let write = try await database.save(transcript, for: id, query: query)
        guard retained.contains(id) else { return }
        guard write.saved else { failed.insert(id); return }
        supplied.removeValue(forKey: id)
        indexed.insert(id)
        if query != term {
            lookup()
        } else if write.matches {
            matches.insert(id)
        }
        await refreshStorageUsage()
    }

    @concurrent private static func readTranscript(_ id: UUID, from store: HistoryStore) async throws -> String {
        let pixels = try await store.image(for: id)
        let analysis = try await PanelModel.recognize(pixels)
        return analysis.transcript
    }
}
