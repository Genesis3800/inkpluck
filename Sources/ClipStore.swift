import CryptoKit
import Foundation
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
    }

    private struct Index: Codable {
        struct Row: Codable, Equatable {
            /// Without the bookmarks of its files.
            var clip: Clip
            /// Tells whether a text has been copied before without reading every clip.
            let digest: Data?
            let storedBytes: Int64
        }
        /// Newest first.
        var rows: [Row] = []

        mutating func sort() {
            rows.sort { HistoryStore.isNewer(($0.clip.date, $0.clip.id), than: ($1.clip.date, $1.clip.id)) }
        }

        mutating func trim(to limit: Int) {
            let surplus = Set(rows.filter { $0.clip.pin == nil }.dropFirst(max(0, limit)).map(\.clip.id))
            rows.removeAll { surplus.contains($0.clip.id) }
        }
    }

    let directory: URL
    private var indexURL: URL { directory.appending(path: "index.json") }
    private func clipURL(_ id: UUID) -> URL { directory.appending(path: "clip-\(id.uuidString).json") }
    /// Texts as TranscriptIndex.normalize leaves them, by digest. Preparing a long one takes much longer than searching it.
    /// NSCache can be used from any thread.
    nonisolated(unsafe) private let searchable = NSCache<NSData, NSData>()

    init(directory: URL? = nil) {
        self.directory = directory ??
            URL.applicationSupportDirectory.appending(path: "PicTexter/Clips", directoryHint: .isDirectory)
        searchable.totalCostLimit = 64 * 1024 * 1024
    }

    // MARK: Reading

    /// The saved clips. Removes what an interrupted save or removal left behind.
    func load() throws -> Snapshot {
        try change { index in
            let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
            index.rows.removeAll { !names.contains(clipURL($0.clip.id).lastPathComponent) }
            let known = Set(index.rows.map { clipURL($0.clip.id).lastPathComponent })
            for name in names where name.hasSuffix(Self.draftSuffix) || (name.hasPrefix("clip-") && !known.contains(name)) {
                try? FileManager.default.removeItem(at: directory.appending(path: name))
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

    /// Saves a copy. A text or files copied before keep their identity and their pin.
    func add(_ capture: ClipCapture, from source: CopySource? = nil, at date: Date, limit: Int) throws -> (id: UUID, snapshot: Snapshot) {
        var contents = Contents(capture, at: date)
        contents.clip.source = source
        let snapshot = try change { index in
            let digest = contents.text.map(Self.digest), paths = contents.clip.files.map(\.path)
            if let position = index.rows.firstIndex(where: { $0.digest == digest && $0.clip.files.map(\.path) == paths }) {
                let known = index.rows.remove(at: position).clip
                var saved = (try? self.contents(of: known.id)) ?? Contents(clip: known, text: contents.text)
                saved.clip.date = date
                saved.clip.source = .updated(saved.clip.source, by: source)
                // A copy without formatting leaves the saved one as it is. Copy as Plain Text makes such a copy too.
                if contents.rtf != nil || contents.html != nil { (saved.rtf, saved.html) = (contents.rtf, contents.html) }
                contents = saved
            }
            index.rows.append(try save(&contents))
            index.sort()
            index.trim(to: limit)
        }
        return (contents.clip.id, snapshot)
    }

    /// Changes one clip. Nothing happens if it has been removed in the meantime.
    func update(_ id: UUID, _ body: (inout Contents) -> Void) throws -> Snapshot {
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
        } undo: {
            // The list still shows the old text, so that has to be what is copied and opened.
            if var replaced { _ = try? save(&replaced) }
        }
    }

    func remove(_ ids: Set<UUID>) throws -> Snapshot { try remove { ids.contains($0) } }

    /// Removes every clip, also one that another running copy of Inkpluck has just saved.
    func removeAll() throws -> Snapshot { try remove { _ in true } }

    private func remove(_ isChosen: (UUID) -> Bool) throws -> Snapshot {
        try change { index in
            for id in index.rows.map(\.clip.id) where isChosen(id) {
                // As with pictures, a locked file keeps its row, so that the user can unlock it and try again.
                let isLocked = try? clipURL(id).resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable
                if isLocked == true { throw CocoaError(.fileWriteNoPermission) }
            }
            index.rows.removeAll { isChosen($0.clip.id) }
        }
    }

    /// Removes the oldest clips beyond the limit. Pinned ones stay and don't count.
    func trim(to limit: Int) throws -> Snapshot {
        try change { $0.trim(to: limit) }
    }

    /// Changes the index while no other running copy of Inkpluck can. `undo` runs if the new index can't be saved.
    private func change(_ body: (inout Index) throws -> Void, undo: () -> Void = {}) throws -> Snapshot {
        try locked {
            var index = try readIndex()
            let before = index.rows
            try body(&index)
            func removeFiles(of rows: [Index.Row], except kept: [Index.Row]) {
                for id in Set(rows.map(\.clip.id)).subtracting(kept.map(\.clip.id)) { try? FileManager.default.removeItem(at: clipURL(id)) }
            }
            do { if index.rows != before { try write(JSONEncoder().encode(index), to: indexURL) } }
            catch {
                // Without its row, a new clip can't be seen or deleted.
                removeFiles(of: index.rows, except: before)
                undo()
                throw error
            }
            // The files go last. A crash leaves one that nothing needs, rather than a row without its text.
            removeFiles(of: before, except: index.rows)
            forgetTexts(of: before, except: index.rows)
            return Snapshot(clips: index.rows.map(\.clip), usedBytes: index.rows.reduce(0) { $0 + $1.storedBytes })
        }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withFileLock(directory.appending(path: ".lock")) { _ in try body() }
    }

    // MARK: Files on disk

    private func readIndex() throws -> Index {
        if FileManager.default.fileExists(atPath: indexURL.path) {
            do { return try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL)) }
            catch is DecodingError {}
        }
        // Without an index, the clips' own files tell everything. One that can't be decoded loses only that clip.
        var index = Index()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasPrefix("clip-") {
            let data = try Data(contentsOf: directory.appending(path: name))
            guard let contents = try? JSONDecoder().decode(Contents.self, from: data),
                  clipURL(contents.clip.id).lastPathComponent == name else { continue }
            index.rows.append(Self.row(for: contents, storedBytes: data.count))
        }
        index.sort()
        try write(JSONEncoder().encode(index), to: indexURL)
        return index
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
    func keepAccess(to urls: [URL], for id: UUID) throws {
        let files = try contents(of: id).clip.files
        var current = files
        for (index, url) in zip(current.indices, urls) { _ = current[index].check(at: url, hasMoved: true) }
        try replace(files, with: current, in: id)
    }

    /// The clip's files as they are now. Names, places and sizes that have changed are saved.
    @concurrent
    func fileStates(of id: UUID) async -> (states: [FileState], haveChanged: Bool) {
        guard let files = try? contents(of: id).clip.files else { return ([], false) }
        var current = files
        let states = current.indices.map { current[$0].find() }
        if current == files { return (states, false) }
        try? replace(files, with: current, in: id)
        return (states, true)
    }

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
                                         .ubiquitousItemDownloadingStatusKey]
        guard !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }),
              let values = try? url.resourceValues(forKeys: keys) else { return .missing }
        // The bookmark of a symbolic link leads to the file behind it, without counting as a move. The row has to name that file,
        // but keeps the link's place, by which it is known when the link is copied again.
        name = url.lastPathComponent
        if hasMoved {
            path = url.path
            bookmark = (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])) ?? bookmark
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
