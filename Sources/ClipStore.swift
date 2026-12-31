import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Keeps copied texts, links, colours and file locations on disk, beside the image history but apart from it. Every clip has
/// a file with all that is known about it. The index repeats what the list shows, so that opening the list reads one small file.
final class ClipStore: Sendable {
    /// All that is kept of a clip.
    struct Contents: Codable, Equatable, Sendable {
        var clip: Clip
        /// Nil for files.
        var text: String?
        var rtf: Data?
        var html: Data?
    }

    struct Snapshot: Sendable {
        /// Newest first.
        let clips: [Clip]
        let usedBytes: Int64
        /// Whether there are also clips or files that this version can't read, and so doesn't show.
        let hasUnreadable: Bool
    }

    private struct Index: Codable, Equatable {
        struct Row: Codable, Equatable {
            /// Without the bookmarks of its files.
            var clip: Clip
            /// Tells whether a text has been copied before without reading every clip.
            let digest: Data?
            let storedBytes: Int64
        }
        /// A row that this version can't decode, such as one with a kind that only a later version knows. It stays as it was,
        /// and so does its file, so that the later version still has the clip. This version doesn't show it.
        struct LaterRow: Codable, Equatable {
            private enum Key: CodingKey { case clip, id, date }
            /// Where its file is, and where it goes in the list when this version can tell.
            let id: UUID, date: Date?
            private let saved: JSONValue

            /// For a file that can't be decoded either, when the index is rebuilt. A later version that can decode it rebuilds the
            /// rest of the row from it.
            init(id: UUID) { (self.id, date, saved) = (id, nil, .object(["clip": .object(["id": .string(id.uuidString)])])) }

            init(from decoder: any Decoder) throws {
                let clip = try decoder.container(keyedBy: Key.self).nestedContainer(keyedBy: Key.self, forKey: .clip)
                // Without an id, its file would look like a leftover, so the index counts as damaged and is rebuilt from the files.
                id = try clip.decode(UUID.self, forKey: .id)
                date = try? clip.decode(Date.self, forKey: .date)
                saved = try JSONValue(from: decoder)
            }

            func encode(to encoder: any Encoder) throws { try saved.encode(to: encoder) }
        }
        /// Newest first.
        var rows: [Row] = []
        /// In the order of the index, which the later version keeps newest first too.
        var later: [LaterRow] = []
        /// All its clips, also those that only a later version can read.
        var ids: Set<UUID> { Set(rows.map(\.clip.id) + later.map(\.id)) }

        private enum CodingKeys: CodingKey { case rows }

        init() {}

        init(from decoder: any Decoder) throws {
            var saved = try decoder.container(keyedBy: CodingKeys.self).nestedUnkeyedContainer(forKey: .rows)
            while !saved.isAtEnd {
                // A row that can't be decoded leaves the container where it was, so it is read again as it is.
                if let row = try? saved.decode(Row.self) { rows.append(row) } else { later.append(try saved.decode(LaterRow.self)) }
            }
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            var saved = container.nestedUnkeyedContainer(forKey: .rows)
            // The later rows go back among the others by date.
            var waiting = later[...]
            for row in rows {
                while let next = waiting.first, let date = next.date,
                      HistoryStore.isNewer((date, next.id), than: (row.clip.date, row.clip.id)) {
                    try saved.encode(waiting.removeFirst())
                }
                try saved.encode(row)
            }
            try saved.encode(contentsOf: waiting)
        }

        mutating func sort() {
            rows.sort { HistoryStore.isNewer(($0.clip.date, $0.clip.id), than: ($1.clip.date, $1.clip.id)) }
        }

        /// The row `kept`, a copy just made, counts as the newest, so the limit never cuts it. Nor does it cut `spared`, a text that
        /// is being edited, which stays as a pinned one does. It counts next, so that an older text goes in its place.
        mutating func trim(to limit: Int, keeping kept: UUID? = nil, sparing spared: UUID? = nil) {
            let unpinned = rows.filter { $0.clip.pin == nil }
            let first = unpinned.filter { $0.clip.id == kept } + unpinned.filter { $0.clip.id == spared && $0.clip.id != kept }
            let counted = first + unpinned.filter { $0.clip.id != kept && $0.clip.id != spared }
            let surplus = Set(counted.dropFirst(max(0, limit)).map(\.clip.id).filter { $0 != spared })
            rows.removeAll { surplus.contains($0.clip.id) }
        }
    }

    let directory: URL
    private var indexURL: URL { directory.appending(path: "index.json") }
    private func clipURL(_ id: UUID) -> URL { directory.appending(path: "clip-\(id.uuidString).json") }
    /// Texts as TranscriptIndex.normalize leaves them, by digest. Preparing a long one takes much longer than searching it.
    /// NSCache can be used from any thread.
    nonisolated(unsafe) private let searchable = NSCache<NSData, NSData>()
    /// Whether `load` has kept files that no row names. Looking for them at every change would slow down each copy.
    private let hasStrayFiles = Atomic(false)
    /// The index as it was last read or written, for as long as index.json is still that file: the same inode, time and size.
    /// Every writer, also another running copy, replaces the file while it holds the lock, so a change is another file.
    private let remembered = Mutex<(version: FileVersion, index: Index)?>(nil)
    private struct FileVersion: Equatable {
        let inode: UInt64, seconds: Int, nanoseconds: Int, size: Int64
    }
    /// Copied files are looked at here, one at a time and in turn, not on Swift's shared threads, which pictures, searches and
    /// quitting need. A file can take for ever to answer, such as one on a server that has stopped answering.
    private let fileQueue = DispatchQueue(label: "Look at copied files")
    /// When a copied file last answered, in nanoseconds since the Mac started.
    private let lastAnswer = Atomic<UInt64>(0)
    /// For checks, which can keep a file waiting here as a disk that has stopped answering would. It runs on the queue for copied
    /// files, with the file's path, just before the file is looked at.
    private let beforeLooking: @Sendable (_ path: String) -> Void

    init(directory: URL? = nil, beforeLooking: @escaping @Sendable (_ path: String) -> Void = { _ in }) {
        self.directory = directory ??
            URL.applicationSupportDirectory.appending(path: "PicTexter/Clips", directoryHint: .isDirectory)
        self.beforeLooking = beforeLooking
        searchable.totalCostLimit = 64 * 1024 * 1024
    }

    // MARK: Reading

    /// The saved clips. Removes what an interrupted save or removal left behind.
    func load() throws -> Snapshot {
        try change(checkingFiles: true) { index in
            let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
            // Only a damaged index has two rows for a clip. One that can be read is enough.
            let shown = Set(index.rows.map(\.clip.id))
            index.later.removeAll { shown.contains($0.id) }
            // A row that can't be decoded while its clip's file can is damaged, or a later version only changed how it writes rows.
            for id in Set(index.later.map(\.id)) {
                guard let data = try? Data(contentsOf: clipURL(id)), let contents = try? JSONDecoder().decode(Contents.self, from: data),
                      contents.clip.id == id else { continue }
                index.later.removeAll { $0.id == id }
                index.rows.append(Self.row(for: contents, storedBytes: data.count))
                index.sort()
            }
            // A row that only a later version can read keeps its file too.
            let known = Set(index.ids.map { clipURL($0).lastPathComponent })
            hasStrayFiles.store(false, ordering: .relaxed)
            for name in names where name.hasSuffix(Self.draftSuffix) || (name.hasPrefix("clip-") && !known.contains(name)) {
                let file = directory.appending(path: name)
                // Only a later version can tell whether it still needs a file that this one can't decode.
                if !name.hasSuffix(Self.draftSuffix),
                   (try? JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))) == nil {
                    hasStrayFiles.store(true, ordering: .relaxed)
                    continue
                }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func snapshot() throws -> Snapshot { try change { _ in } }

    func contents(of id: UUID) throws -> Contents {
        try JSONDecoder().decode(Contents.self, from: Data(contentsOf: clipURL(id)))
    }

    /// The clips whose whole text or file names contain a query that TranscriptIndex.normalize has prepared.
    @concurrent
    func matches(_ normalizedQuery: String) async -> Set<UUID> {
        guard let index = try? locked({ try readIndex() }) else { return [] }
        let query = Data(normalizedQuery.utf8)
        var found: Set<UUID> = []
        for row in index.rows where !Task.isCancelled {
            if searchableText(of: row).range(of: query) != nil { found.insert(row.clip.id) }
        }
        // A text that was deleted during the search was put back into memory by it.
        if let now = try? locked({ try readIndex() }) { forgetTexts(of: index.rows, except: now.rows) }
        return found
    }

    private func searchableText(of row: Index.Row) -> Data {
        guard let digest = row.digest else {
            return Data(TranscriptIndex.normalize(row.clip.files.map(\.name).joined(separator: "\n")).utf8)
        }
        if let known = searchable.object(forKey: digest as NSData) { return known as Data }
        guard let text = try? contents(of: row.clip.id).text else { return Data() }
        let normalized = Data(TranscriptIndex.normalize(text).utf8)
        // The text may have been edited since the index was read.
        searchable.setObject(normalized as NSData, forKey: Self.digest(of: text) as NSData, cost: normalized.count)
        return normalized
    }

    /// Removed and edited texts don't stay in memory.
    private func forgetTexts(of rows: [Index.Row], except kept: [Index.Row]) {
        for digest in Set(rows.compactMap(\.digest)).subtracting(kept.compactMap(\.digest)) {
            searchable.removeObject(forKey: digest as NSData)
        }
    }

    // MARK: Changing

    /// Saves a copy. A text or files copied before keep their identity and their pin. The limit doesn't take `edited`, the text
    /// that is being edited.
    func add(_ capture: ClipCapture, from source: CopySource? = nil, at date: Date, limit: Int,
             sparing edited: UUID? = nil) throws -> (id: UUID, snapshot: Snapshot) {
        var contents = Contents(capture, at: date)
        contents.clip.source = source
        let fresh = contents.clip.id
        let snapshot = try change { index in
            // A list beyond the limit, as after a lower limit came from elsewhere, loses no more than this copy adds. Only Settings
            // takes more, and asks first.
            let room = max(limit, index.rows.count { $0.clip.pin == nil })
            // At the top, also when the saved texts carry later dates, as after the clock was set back.
            let top = HistoryStore.date(date, onTopOf: index.rows.map(\.clip.date).max())
            contents.clip.date = top
            let digest = contents.text.map(Self.digest), paths = contents.clip.files.map(\.path)
            if let position = index.rows.firstIndex(where: { $0.digest == digest && $0.clip.files.map(\.path) == paths }) {
                let known = index.rows.remove(at: position).clip
                var saved = (try? self.contents(of: known.id)) ?? Contents(clip: known, text: contents.text)
                saved.clip.date = top
                saved.clip.source = .updated(saved.clip.source, by: source)
                // A copy without formatting leaves the saved one as it is. Copy as Plain Text makes such a copy too.
                if contents.rtf != nil || contents.html != nil { (saved.rtf, saved.html) = (contents.rtf, contents.html) }
                contents = saved
            }
            index.rows.append(try save(&contents))
            index.sort()
            index.trim(to: room, keeping: contents.clip.id, sparing: edited)
            // A new copy that the limit cuts at once leaves no file that no row shows. A text copied before is in the index, so its
            // file goes after the index, as the file of every removed row does.
            if contents.clip.id == fresh, !index.ids.contains(fresh) { try? FileManager.default.removeItem(at: clipURL(fresh)) }
        }
        return (contents.clip.id, snapshot)
    }

    /// Changes one clip. Nothing happens if it has been removed in the meantime.
    func update(_ id: UUID, _ body: (inout Contents) -> Void) throws -> Snapshot { try update(id, body, then: { _ in }) }

    /// Pins a clip at a place among the pinned ones, or unpins it. No copy removes more texts than it adds, so an unpin that
    /// leaves one more than `limit` takes the oldest one that isn't pinned at once, but not `spared`, a text that is being edited.
    /// A list that is over by more waits for Settings.
    func setPin(_ pin: Double?, for id: UUID, limit: Int? = nil, sparing spared: UUID? = nil) throws -> Snapshot {
        try update(id, { $0.clip.pin = pin }, then: { index in
            let unpinned = index.rows.filter { $0.clip.pin == nil }
            guard pin == nil, let limit, unpinned.count == limit + 1,
                  let oldest = unpinned.last(where: { $0.clip.id != spared })?.clip.id else { return }
            index.rows.removeAll { $0.clip.id == oldest }
        })
    }

    /// `finish` changes the list too, in the same save, once the clip has changed.
    private func update(_ id: UUID, _ body: (inout Contents) -> Void, then finish: (inout Index) -> Void) throws -> Snapshot {
        var replaced: Contents?
        return try change { index in
            guard let position = index.rows.firstIndex(where: { $0.clip.id == id }) else { return }
            let saved = try contents(of: id)
            var contents = saved
            body(&contents)
            guard contents != saved else { return }
            replaced = saved
            let row = try save(&contents)
            index.rows[position] = row
            if row.digest != nil { index.rows.removeAll { $0.clip.id != id && $0.digest == row.digest && $0.clip.pin == nil } }
            finish(&index)
        } undo: {
            // The list still shows the old text, so that has to be what is copied and opened.
            if var replaced { _ = try? save(&replaced) }
        }
    }

    func remove(_ ids: Set<UUID>) throws -> Snapshot { try remove { ids.contains($0.id) } }

    /// Removes the clips that aren't pinned and were last copied before `cutoff`, as they are on disk now. Another running copy
    /// may have pinned one, or copied it again, since this one read them.
    func removeOld(before cutoff: Date) throws -> Snapshot { try remove { $0.pin == nil && $0.date < cutoff } }

    /// Removes every clip, also one that another running copy of Inkpluck has just saved, and one that only a later version
    /// can read.
    func removeAll() throws -> Snapshot { try remove(clearing: true) { _ in true } }

    /// The same, but a clip last copied after `newest` stays, as one copied while Clear Everything removes the pictures first.
    /// Without a date no clip goes, only what this version can't read.
    func removeAll(upTo newest: Date?) throws -> Snapshot {
        try remove(clearing: true) { clip in newest.map { clip.date <= $0 } ?? false }
    }

    private func remove(clearing: Bool = false, _ isChosen: (Clip) -> Bool) throws -> Snapshot {
        try change(clearing: clearing) { index in
            for row in index.rows where isChosen(row.clip) {
                // As with pictures, a locked file keeps its row, so that the user can unlock it and try again.
                let isLocked = try? clipURL(row.clip.id).resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable
                if isLocked == true { throw CocoaError(.fileWriteNoPermission) }
            }
            index.rows.removeAll { isChosen($0.clip) }
            if clearing { index.later = [] }
        }
    }

    /// Removes the oldest clips beyond the limit. Pinned ones stay and don't count.
    func trim(to limit: Int) throws -> Snapshot {
        try change { $0.trim(to: limit) }
    }

    /// Changes the index while no other running copy of Inkpluck can. `undo` runs if the new index can't be saved. `clearing`
    /// also takes the files that `load` keeps although no row names them. `checkingFiles` looks first whether every row has its file.
    private func change(clearing: Bool = false, checkingFiles: Bool = false, _ body: (inout Index) throws -> Void,
                        undo: () -> Void = {}) throws -> Snapshot {
        try locked {
            var index = try readIndex(checkingFiles: checkingFiles)
            let before = index
            try body(&index)
            // All ids count together, as a rebuilt row goes from the later ones to the others and still needs its file.
            func removeFiles(of ids: Set<UUID>) { for id in ids { try? FileManager.default.removeItem(at: clipURL(id)) } }
            do { if index != before { try writeIndex(index) } }
            catch {
                // Without its row, a new clip can't be seen or deleted.
                removeFiles(of: index.ids.subtracting(before.ids))
                undo()
                throw error
            }
            // The files go last. A crash leaves one that nothing needs, rather than a row without its text.
            removeFiles(of: before.ids.subtracting(index.ids))
            if clearing, let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
                // A clip that stays keeps its file.
                let kept = Set(index.ids.map { clipURL($0).lastPathComponent })
                for name in names where name.hasPrefix("clip-") && !kept.contains(name) {
                    try? FileManager.default.removeItem(at: directory.appending(path: name))
                }
                hasStrayFiles.store(false, ordering: .relaxed)
            }
            forgetTexts(of: before.rows, except: index.rows)
            return Snapshot(clips: index.rows.map(\.clip), usedBytes: index.rows.reduce(0) { $0.addingSize($1.storedBytes) },
                            hasUnreadable: !index.later.isEmpty || hasStrayFiles.load(ordering: .relaxed))
        }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withFileLock(directory.appending(path: ".lock")) { _ in try body() }
    }

    // MARK: Files on disk

    private func readIndex(checkingFiles: Bool = false) throws -> Index {
        let version = indexVersion()
        if !checkingFiles, let version, let known = remembered.withLock({ $0 }), known.version == version { return known.index }
        func remembering(_ index: Index) -> Index {
            if let version { remembered.withLock { $0 = (version, index) } }
            return index
        }
        var index = Index()
        if FileManager.default.fileExists(atPath: indexURL.path) {
            do {
                index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
                guard checkingFiles else { return remembering(index) }
                // Files are written before the index and removed after it, so no crash leaves a row without its file. If there is
                // one, its id is damaged, and the file that it meant has no row.
                let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), count = index.rows.count
                index.rows.removeAll { !names.contains(clipURL($0.clip.id).lastPathComponent) }
                if index.rows.count == count { return remembering(index) }
            } catch is DecodingError {}
        }
        // Without a row, a clip's own file tells everything. One that can't be read or decoded loses only that clip. It still
        // gets a row, in case a later version can read it, or it can be read again later.
        let known = Set(index.ids.map { clipURL($0).lastPathComponent })
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasPrefix("clip-") && !known.contains(name) {
            let data = try? Data(contentsOf: directory.appending(path: name))
            let contents = data.flatMap { try? JSONDecoder().decode(Contents.self, from: $0) }
            if let data, let contents, clipURL(contents.clip.id).lastPathComponent == name {
                index.rows.append(Self.row(for: contents, storedBytes: data.count))
            } else if contents == nil, let id = UUID(uuidString: String(name.dropFirst("clip-".count).dropLast(".json".count))) {
                index.later.append(Index.LaterRow(id: id))
            }
        }
        index.sort()
        try writeIndex(index)
        return index
    }

    private func writeIndex(_ index: Index) throws {
        // Forgotten first, so that whatever a write that fails leaves behind is read again.
        remembered.withLock { $0 = nil }
        try write(JSONEncoder().encode(index), to: indexURL)
        if let version = indexVersion() { remembered.withLock { $0 = (version, index) } }
    }

    private func indexVersion() -> FileVersion? {
        var info = stat()
        guard stat(indexURL.path, &info) == 0 else { return nil }
        return FileVersion(inode: info.st_ino, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                           size: info.st_size)
    }

    /// Writes a clip's file, which comes before the index, and returns the clip's new row.
    private func save(_ contents: inout Contents) throws -> Index.Row {
        contents.describe()
        let data = try JSONEncoder().encode(contents)
        try write(data, to: clipURL(contents.clip.id))
        return Self.row(for: contents, storedBytes: data.count)
    }

    private static func row(for contents: Contents, storedBytes: Int) -> Index.Row {
        var clip = contents.clip
        for index in clip.files.indices { clip.files[index].bookmark = nil }
        return Index.Row(clip: clip, digest: contents.text.map(digest), storedBytes: Int64(storedBytes))
    }

    private static func digest(of text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    private static let draftSuffix = ".new"

    /// Replaces a file in one step, so that a crash leaves either the old one or the new one.
    private func write(_ data: Data, to url: URL) throws {
        let draft = directory.appending(path: url.lastPathComponent + Self.draftSuffix)
        defer { try? FileManager.default.removeItem(at: draft) }
        try data.write(to: draft)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draft.path)
        guard rename(draft.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

extension Int64 {
    /// Adds a size, but stops at the largest number instead of stopping Inkpluck. A size near it, or one below 0, which counts
    /// as nothing, comes only from an index that was changed by hand.
    func addingSize(_ size: Int64) -> Int64 {
        let (sum, overflow) = addingReportingOverflow(Swift.max(0, size))
        return overflow ? .max : sum
    }
}

/// Any JSON, kept as it was read, for a row that only a later version can decode.
private enum JSONValue: Codable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        // A few hundred levels overflow the small stack of the threads that search, and no version needs nearly this many.
        guard decoder.codingPath.count < 50 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Nested too deeply."))
        }
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}

extension ClipStore.Contents {
    /// Saving fills in what the list shows.
    init(_ capture: ClipCapture, at date: Date) {
        clip = Clip(id: UUID(), date: date, kind: .files, title: "")
        switch capture {
        case .text(let text, let rtf, let html): (self.text, self.rtf, self.html) = (text, rtf, html)
        case .files(let urls): clip.files = urls.map(CopiedFile.init)
        }
    }

    /// Brings what the list shows in line with the contents.
    fileprivate mutating func describe() {
        if let text {
            clip.kind = ClipKind.kind(of: text)
            clip.title = Clip.title(of: text)
        } else {
            clip.title = Clip.title(of: clip.files)
        }
    }
}

// MARK: - Copied files

extension ClipStore {
    /// Takes lasting access to files that have just been copied, and notes their types and sizes.
    func keepAccess(to urls: [URL], for id: UUID) async throws {
        try await onFileQueue { [self] in
            let files = try contents(of: id).clip.files
            var current = files
            for (index, url) in zip(current.indices, urls) {
                beforeLooking(url.path)
                _ = current[index].check(at: url, hasMoved: true)
                answered()
            }
            try replace(files, with: current, in: id)
        }
    }

    /// The clip's files as they are now, or the first `count` of them. Names, places and sizes that have changed are saved.
    func fileStates(of id: UUID, first count: Int = .max) async -> (states: [FileState], haveChanged: Bool) {
        await onFileQueue { [self] in
            guard let files = try? contents(of: id).clip.files else { return ([], false) }
            var current = files
            let states = current.indices.prefix(count).map { index in
                defer { answered() }
                beforeLooking(current[index].path)
                return current[index].find()
            }
            if current == files { return (states, false) }
            try? replace(files, with: current, in: id)
            return (states, true)
        }
    }

    /// What `body` gives, or nil if meanwhile no copied file answers for five seconds, as when one doesn't answer at all and the
    /// others wait for it in turn. `body` goes on after that.
    func whileFilesAnswer<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T? {
        let start = DispatchTime.now().uptimeNanoseconds
        return await withCheckedContinuation { continuation in
            let waiting = Mutex<CheckedContinuation<T?, Never>?>(continuation)
            @Sendable func answer(_ value: T?) { waiting.withLock { $0.take() }?.resume(returning: value) }
            Task { answer(await body()) }
            // Twice a second, on a thread that doesn't depend on the files or on Swift's shared threads.
            @Sendable func look() {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in
                    guard waiting.withLock({ $0 != nil }) else { return }
                    if DispatchTime.now().uptimeNanoseconds > max(start, lastAnswer.load(ordering: .relaxed)) + 5_000_000_000 {
                        answer(nil)
                    } else {
                        look()
                    }
                }
            }
            look()
        }
    }

    /// Does `work` on the queue for copied files, after what was asked of it before.
    private func onFileQueue<T: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> T) async throws(Failure) -> T {
        try await withCheckedContinuation { continuation in
            fileQueue.async { continuation.resume(returning: Result(catching: work)) }
        }.get()
    }

    private func answered() { lastAnswer.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed) }

    private func replace(_ files: [CopiedFile], with current: [CopiedFile], in id: UUID) throws {
        _ = try update(id) {
            // Another check that finished first knows as much.
            if $0.clip.files == files { $0.clip.files = current }
        }
    }

    /// Works out how large copied folders are, for at most five seconds. Returns false if there is nothing new to show.
    func measureFolders(of urls: [URL], for id: UUID) -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        var sizes: [String: Int64] = [:]
        for url in urls { sizes[url.path] = CopiedFile.folderSize(at: url, before: deadline) }
        guard !sizes.isEmpty else { return false }
        let saved = try? update(id) {
            for index in $0.clip.files.indices {
                if let size = sizes[$0.clip.files[index].path] { $0.clip.files[index].byteCount = size }
            }
        }
        return saved != nil
    }
}

extension CopiedFile {
    /// Goes by the address alone, as a row appears before a slow disk has answered.
    init(_ url: URL) {
        name = url.lastPathComponent
        path = url.path
        isFolder = url.hasDirectoryPath
        type = UTType(filenameExtension: url.pathExtension)?.identifier
    }

    /// Finds the file by its bookmark, also after it has been moved or renamed.
    fileprivate mutating func find() -> FileState {
        guard let bookmark else { return check(at: URL(filePath: path), hasMoved: true) }
        var hasMoved = false
        func resolve(_ options: URL.BookmarkResolutionOptions) -> URL? {
            try? URL(resolvingBookmarkData: bookmark, options: options.union([.withoutUI, .withoutMounting]), relativeTo: nil,
                     bookmarkDataIsStale: &hasMoved)
        }
        // Without the access it was made with, a bookmark still tells where the file is.
        guard let url = resolve(.withSecurityScope) ?? resolve([]) else { return .missing }
        return check(at: url, hasMoved: hasMoved)
    }

    /// Brings the file's details up to date, and after a move also its name, place and bookmark. Only looks at its details, as
    /// reading the file itself could download it from iCloud.
    fileprivate mutating func check(at url: URL, hasMoved: Bool) -> FileState {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentTypeKey, .isUbiquitousItemKey,
                                         .ubiquitousItemDownloadingStatusKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }),
              let values = try? url.resourceValues(forKeys: keys) else { return .missing }
        // The bookmark of a symbolic link leads to the file behind it, without counting as a move. The row has to name that file,
        // but keeps the link's place, by which it is known when the link is copied again.
        name = url.lastPathComponent
        if hasMoved {
            path = url.path
            // Making a bookmark opens the file, which a named pipe or a device can keep waiting for ever. So only a file or a
            // folder gets one, and a link goes by what it leads to.
            let behind: URLResourceValues? = values.isSymbolicLink == true
                ? (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])) : values
            if behind?.isRegularFile == true || behind?.isDirectory == true {
                bookmark = (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])) ?? bookmark
            }
        }
        isFolder = values.isDirectory == true && values.isPackage != true
        type = values.contentType?.identifier
        // A folder keeps the size it had when it was copied, as finding that again can take a while.
        if values.isDirectory != true { byteCount = values.fileSize.map(Int64.init) }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded { return .inCloud(url) }
        return .available(url)
    }

    /// How much a folder holds. Nil if this isn't a folder, or if not all of it can be counted in time. Links aren't followed,
    /// and nothing is downloaded.
    static func folderSize(at url: URL, before deadline: ContinuousClock.Instant) -> Int64? {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
        // Listing a folder that is only in iCloud would fetch it. With this, listing it fails instead.
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }
        var isComplete = true
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) { _, _ in
            isComplete = false
            return false
        }
        var size: Int64 = 0
        while let file = contents?.nextObject() as? URL {
            guard .now < deadline else { return nil }
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            size += Int64(values.fileSize ?? 0)
        }
        return isComplete ? size : nil
    }
}
