import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

struct HistoryEntry: Identifiable, Sendable {
    let id: UUID
    let date: Date
    let thumbnail: CGImage?
    var byteCount: Int64 = 0
    /// The place among the pinned items, smallest first. Nil when the image isn't pinned.
    var pin: Double?
    /// Nil when nobody knows, as for images saved by 1.0.0.
    var source: CopySource?
}

struct SelectedFragment: Codable, Identifiable, Sendable {
    let id: UUID
    var span: FragmentSpan
    var text: String
    /// Which drag added the piece, counted per image. All pieces of one drag share it. Drafts saved before it existed have none.
    var drag: Int?

    init(_ span: FragmentSpan, drag: Int? = nil) {
        id = UUID()
        self.span = span
        text = span.text
        self.drag = drag
    }
}

/// Separators added to existing highlights by one connecting drag. Older builds see their
/// complete text and geometry in the fragments and simply ignore this optional metadata.
struct FragmentJoin: Codable, Sendable {
    struct Space: Codable, Sendable {
        let owner: UUID
        let leading: Bool
        let source: String
        var previewLength: Int // UTF-16, updated when Copy Preview is edited
        let originalRange: Range<Int>
        let joinedRange: Range<Int>

        var range: Range<Int> { leading ? joinedRange.prefix(source.count) : joinedRange.suffix(source.count) }
    }
    let drag: Int
    var spaces: [Space]
    /// Original copy order, only when the join rearranged existing fragments.
    var previousOrder: [UUID]?
    /// Participating old highlights in their joined order. Intervening selections can move independently.
    var members: [UUID]?
}

/// Stored UTF-16 ranges must still fit the text produced by the current recognizer.
func validSelectionRanges(_ ranges: [NSRange], in text: String) -> [NSRange] {
    let length = text.utf16.count
    return ranges.filter {
        $0.location >= 0 && $0.location < length && $0.length > 0 &&
            $0.length <= length - $0.location && Range($0, in: text) != nil
    }
}

struct SavedSelection: Codable, Sendable {
    var fragments: [SelectedFragment] = []
    var joins: [FragmentJoin]?
    var nativeText = ""
    var nativeRanges: [NSRange] = []
    var mode: ResultViewMode = .verify
    // An older image selection can also be viewed in the transcript before its geometry is recovered.
    var preservesImageText: Bool?
    // Preserve original OCR text and ranges for verification, even when the user edits the preview.
    var nativePreview: String?
    var tableSelection: TableSelection?

    /// A range can remain in bounds after recognition changes but point to different words.
    /// Drafts saved by builds that selected through VisionKit's overlay may have separators between disjoint ranges.
    func trustedRanges(in transcript: String) -> [NSRange] {
        guard !nativeRanges.isEmpty, !nativeText.isEmpty else { return [] }
        let saved = nativeText as NSString
        let text = transcript as NSString
        let valid = Set(validSelectionRanges(nativeRanges, in: transcript))
        for separator in ["", "\n", " ", "\r\n"] {
            var offset = 0
            var matches: [NSRange] = []
            for (index, range) in nativeRanges.enumerated() {
                if index > 0 {
                    let length = separator.utf16.count
                    guard length <= saved.length - offset,
                          saved.substring(with: NSRange(location: offset, length: length)) == separator else { break }
                    offset += length
                }
                guard range.length > 0, range.length <= saved.length - offset else { break }
                let piece = saved.substring(with: NSRange(location: offset, length: range.length))
                offset += range.length
                if valid.contains(range), text.substring(with: range) == piece {
                    matches.append(range)
                }
                if index == nativeRanges.count - 1, offset == saved.length { return matches }
            }
        }
        return []
    }
}

enum HistoryChange: Equatable, Sendable {
    /// `expire` removes the images that aren't pinned and were last copied before a date, except those in `keeping`. The store
    /// finds them when it applies the change.
    case limit(Int), remove(Set<UUID>), clear, expire(before: Date, keeping: Set<UUID>)

    /// A limit leaves pinned images alone. Clearing and removing don't.
    func plan(for orderedIDs: [UUID], pinned: Set<UUID> = []) -> HistoryChangePlan {
        switch self {
        case .clear: return HistoryChangePlan(change: self, affectedIDs: Set(orderedIDs))
        case .remove(let ids): return HistoryChangePlan(change: self, affectedIDs: ids)
        case .expire: return HistoryChangePlan(change: self, affectedIDs: [])
        case .limit(let limit):
            let counted = orderedIDs.filter { !pinned.contains($0) }
            return HistoryChangePlan(change: self, affectedIDs: Set(counted.dropFirst(max(0, limit))))
        }
    }
}

struct HistoryChangePlan: Equatable, Sendable {
    let change: HistoryChange
    let affectedIDs: Set<UUID>
}

enum HistoryChangeOutcome: Equatable, Sendable {
    case applied, stale(HistoryChangePlan), targetsMissing
}

struct HistoryClipboardVersion: Codable, Equatable, Sendable {
    let board: String
    let boot: String
    let version: Int

    /// Whether this copy was made after the other one, as far as their numbers tell. The clipboard counts from the start again
    /// after logging in.
    func isLater(than other: Self) -> Bool { board == other.board && boot == other.boot && version > other.version }
}

struct HistoryMoment: Codable, Sendable {
    let boot: String
    let uptime: TimeInterval
    static var now: Self { Self(boot: bootSession, uptime: ProcessInfo.processInfo.systemUptime) }

    static let bootSession: String = {
        var bytes = [CChar](repeating: 0, count: 64)
        var count = bytes.count
        if sysctlbyname("kern.bootsessionuuid", &bytes, &count, nil, 0) == 0 {
            return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return String(Int((Date.timeIntervalSinceReferenceDate - ProcessInfo.processInfo.systemUptime).rounded()))
    }()

}

struct HistorySettings: Codable, Sendable {
    static let imageLimits = 1...1000
    /// The largest limit that 1.0.0 knows. While a picture is pinned it is written where 1.0.0 looks for the limit, as 1.0.0 counts
    /// pinned pictures too and would remove some.
    static let limitForOlderVersions = 499
    var limit = 20
    var isPaused = false
    /// When the pause ends by itself. Added after 1.0.0, which stays paused until the user resumes.
    var pausedUntil: Date?
    /// For all items. 1.0.0 drops this together with the pins, and so does a repair, so that nothing goes for its age until the
    /// user chooses again.
    var keepTime: KeepTime?
    var ignoredClipboard: HistoryClipboardVersion?
    var clearedAt: HistoryMoment?
    /// When the last pause with an end ran out. Added after 1.0.0, which drops it.
    var pauseRanOut: Date?
    /// What was on the clipboard once that pause had been ended. `ignoredClipboard` can't tell for long, as another running copy
    /// may still save an older number there.
    var clipboardAfterPause: HistoryClipboardVersion?

    /// Another running copy looks at the clipboard every 200 ms, so it may notice a copy from a pause's last moment only after
    /// the end. A second leaves room for a busy Mac.
    static let lateNotice: TimeInterval = 1

    /// Whether a copy noticed at `date` may have been made during a pause. Goes by the time too, as the running copy that was
    /// paused may have quit before it could resume.
    func refuses(_ copy: HistoryClipboardVersion, noticedAt date: Date) -> Bool {
        if isPaused { return pausedUntil.map { date < $0 + Self.lateNotice } ?? true }
        // What was on the clipboard once the pause was ended stays out, however late it is noticed. After logging in again a new
        // copy can get the same number, but by then a launch has cleared `ignoredClipboard`.
        if copy == clipboardAfterPause, copy == ignoredClipboard { return true }
        // Not if the clock was set back to before the end, as every copy would then stay out while nothing shows a pause.
        guard let pauseRanOut, pauseRanOut <= .now, date < pauseRanOut + Self.lateNotice else { return false }
        // The clipboard counts its copies. In the second after the end, a higher number than it had by then means a later copy.
        return date < pauseRanOut || clipboardAfterPause.map { copy.isLater(than: $0) } != true
    }
}

final class HistoryStore: Sendable {
    struct Snapshot: Sendable {
        let entries: [HistoryEntry]
        let settings: HistorySettings
        let usedBytes: Int64
        let sampledAt: ContinuousClock.Instant
        let cleanupPending: Bool
    }

    struct DraftSize: Sendable {
        let bytes: Int64
        let savedAt: ContinuousClock.Instant
    }

    private struct Record: Codable {
        let id: UUID
        var date: Date
        let fingerprint: String
        /// Added after 1.0.0, which ignores both and leaves them out when it rewrites the index.
        var pin: Double?
        var source: CopySource?
    }

    private struct Index: Codable {
        var entries: [Record] = []
        var preferences: HistorySettings?
        var pendingRemoval: RemovalIntent?
        /// The user's limit while anything is pinned. 1.0.0 ignores it, and would remove the pinned images to keep to its own.
        var limit: Int?
        var settings: HistorySettings { preferences ?? HistorySettings() }
        /// The images that the limit counts, newest first. Pinned ones are kept on top of these.
        var unpinned: [Record] { entries.filter { $0.pin == nil } }
        var newest: Date? { entries.map(\.date).max() }

        mutating func sortByRecency() {
            entries.sort { HistoryStore.isNewer(($0.date, $0.id), than: ($1.date, $1.id)) }
        }
    }

    /// The history's order: newest first. Images saved at the same moment keep one fixed order, which the list shares.
    static func isNewer(_ a: (date: Date, id: UUID), than b: (date: Date, id: UUID)) -> Bool {
        a.date == b.date ? a.id.uuidString > b.id.uuidString : a.date > b.date
    }

    /// `date`, or just after `newest` if that is later, so that a copy goes at the top also when the saved ones carry later
    /// dates, as after the clock was set back. Nothing comes after the largest date that a file can hold.
    static func date(_ date: Date, onTopOf newest: Date?) -> Date {
        guard let next = newest?.timeIntervalSinceReferenceDate.nextUp, next.isFinite else { return date }
        return max(date, Date(timeIntervalSinceReferenceDate: next))
    }

    private struct RemovalIntent: Codable {
        let ids: Set<UUID>
        let settingsAfterRemoval: HistorySettings
        let clearing: Bool
        let addedID: UUID?
    }

    private let directory: URL
    private struct FileVersion: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
        let size: Int64
    }
    private struct CachedThumbnail {
        let version: FileVersion
        weak var image: CGImage?
    }
    private struct ScannedImage {
        let preview: CGImage?
        let imageBytes: Int64
        let draftPath: String
        /// The saved reading arrives after capture, so it is measured again with the draft.
        let readingPath: String
    }
    /// The index as it was last read or written, for as long as index.json is still that file: the same inode, time and size.
    /// Every writer, also another running copy or 1.0.0, replaces the file while it holds the lock, so a change is another file.
    private let remembered = Mutex<(version: FileVersion, index: Index)?>(nil)
    // The list owns the bitmap. Remember its file version so refreshing Storage can reuse it.
    private let cachedThumbnails = Mutex<[UUID: CachedThumbnail]>([:])
    // Repeated edits need to validate the existing draft only if another writer replaced it.
    private let validatedDraft = Mutex<(id: UUID, version: FileVersion)?>(nil)
    private var indexURL: URL { directory.appending(path: "index.json") }
    private var transcripts: TranscriptIndex { TranscriptIndex(directory: directory) }

    init(directory: URL? = nil) {
        // The folder keeps the name it had when the app was called PicTexter, so history moved from those installs opens as is.
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "PicTexter/History", directoryHint: .isDirectory)
    }

    @concurrent
    func snapshot() async throws -> Snapshot {
        var (index, version, token) = try withIndexLock { fd in
            let index = try readIndex()
            return (index, try fileVersion(of: indexURL), try draftToken(fd))
        }

        // Directory enumeration can be slow. Recheck candidates under the lock before
        // removing anything: a capture in another process may have just committed it.
        let known = Set(index.entries.map(\.id))
        cachedThumbnails.withLock { $0 = $0.filter { known.contains($0.key) } }
        var orphans: [String] = [], leftovers: [String] = []
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        for name in names ?? [] {
            if let id = entryID(named: name) {
                if !known.contains(id) { orphans.append(name) }
            } else if Self.isLeftover(name) {
                leftovers.append(name)
            }
        }
        // The index can be readable even when macOS denies listing the directory.
        // Keep its images available and defer the sweep until the directory is accessible.
        var cleanupPending = names == nil
        if !orphans.isEmpty || !leftovers.isEmpty {
            cleanupPending = try withIndexLock {
                let indexed = Set(try readIndex().entries.map(\.id))
                return removeLeftovers(leftovers + orphans.filter { entryID(named: $0).map(indexed.contains) == false }) != nil
            }
        }

        // The original and its preview are immutable for an ID. Retain their results if
        // an overlapping insertion, trim, or draft edit makes us revalidate the index.
        var images: [UUID: ScannedImage] = [:]
        var retries = 0
        while true {
            let loaded = try index.entries.map { record in
                try Task.checkCancellation()
                if let image = images[record.id] { return image }
                let preview = try? storedThumbnail(for: record.id, lockForRepair: true)
                let bytes = try fileSize(imageURL(record.id)) + fileSize(thumbnailURL(record.id))
                let image = ScannedImage(preview: preview, imageBytes: bytes, draftPath: draftURL(record.id).path,
                                         readingPath: readingURL(record.id).path)
                images[record.id] = image
                return image
            }
            func readDraftSizes() throws -> [HistoryEntry] {
                try zip(index.entries, loaded).map { record, image in
                    let bytes = try image.imageBytes + fileSize(atPath: image.draftPath) + fileSize(atPath: image.readingPath)
                    return HistoryEntry(id: record.id, date: record.date, thumbnail: image.preview, byteCount: bytes,
                                        pin: record.pin, source: record.source)
                }
            }
            var entries = try readDraftSizes()
            let sampledAt = try withIndexLock { fd -> ContinuousClock.Instant? in
                let currentVersion = try fileVersion(of: indexURL)
                let currentToken = try draftToken(fd)
                guard currentVersion != version || currentToken != token else { return .now }
                if currentVersion == version, retries >= 2 {
                    // A continuously changing draft must not starve a snapshot. Only stat
                    // the prepared draft paths here. No directory walk or image decoding.
                    entries = try readDraftSizes()
                    return .now
                }
                if currentVersion != version {
                    index = try readIndex()
                    version = try fileVersion(of: indexURL) // Recovery can replace index.json.
                }
                token = currentToken
                return nil
            }
            if let sampledAt {
                let usedBytes = entries.reduce(Int64(0)) { $0 + $1.byteCount }
                return Snapshot(entries: entries, settings: index.settings, usedBytes: usedBytes, sampledAt: sampledAt,
                                cleanupPending: cleanupPending)
            }
            retries += 1
        }
    }

    struct Insertion: Sendable {
        let entry: HistoryEntry
        var evicted: Set<UUID> = []
    }

    @concurrent
    func insert(_ pixels: CGImage, at date: Date = Date(), promoteExisting: Bool = true,
                automaticClipboard: HistoryClipboardVersion? = nil, submittedAt: HistoryMoment = .now,
                pixelsPerPoint: Double = 1) async throws -> HistoryEntry? {
        try await capture(pixels, at: date, promoteExisting: promoteExisting, automaticClipboard: automaticClipboard,
                          submittedAt: submittedAt, pixelsPerPoint: pixelsPerPoint)?.entry
    }

    /// `pixelsPerPoint` is saved in the picture as its resolution, so the zoom can show it at the size it had on screen.
    /// `noticed` is when the copy was first seen, if that was before `date`.
    @concurrent
    func capture(_ pixels: CGImage, at date: Date, noticedAt noticed: Date? = nil, promoteExisting: Bool,
                 automaticClipboard: HistoryClipboardVersion?, submittedAt: HistoryMoment,
                 pixelsPerPoint: Double = 1, source: CopySource? = nil) async throws -> Insertion? {
        try Task.checkCancellation()
        let fingerprint = try Self.fingerprint(pixels)
        let promotionDate = promoteExisting ? date : nil
        let duplicate = try withIndexLock {
            var index = try readIndex()
            guard accepts(index.settings, automaticClipboard, submittedAt, noticedAt: noticed ?? date) else { return (false, nil as HistoryEntry?) }
            let existing = try existingEntry(fingerprint, promotingTo: promotionDate, from: source, index: &index)
            return (existing != nil || index.unpinned.count <= index.settings.limit, existing)
        }
        guard duplicate.0 else { return nil }
        if let existing = duplicate.1 { return Insertion(entry: existing) }

        // Prepare outside the index lock so a quick edit or quit never waits for PNG compression.
        let staging = try makeStaging()
        defer { discard(staging) }
        let staged = staging.folder
        let stagedImage = staged.appending(path: "image.png")
        try Self.writePNG(pixels, to: stagedImage, pixelsPerPoint: pixelsPerPoint)
        try Task.checkCancellation()
        let thumbnail = try Self.thumbnail(of: stagedImage)
        try Self.writePNG(thumbnail, to: staged.appending(path: "row.png"))
        try Task.checkCancellation()

        return try withIndexLock {
            try Task.checkCancellation()
            var index = try readIndex()
            guard accepts(index.settings, automaticClipboard, submittedAt, noticedAt: noticed ?? date) else { return nil }
            if let duplicate = try existingEntry(fingerprint, promotingTo: promotionDate, from: source, index: &index) {
                return Insertion(entry: duplicate)
            }
            // A history with more pictures than its limit, as an older version can leave it, stays intact until the user approves
            // a trim, or Inkpluck removes the one picture too many that 2.0.0 can leave. So a new picture only ever pushes out the
            // oldest one.
            guard index.unpinned.count <= index.settings.limit else { return nil }
            let record = Record(id: UUID(), date: Self.date(date, onTopOf: index.newest), fingerprint: fingerprint, source: source)
            index.entries.append(record)
            index.sortByRecency()
            let evicted = Set(index.unpinned.dropFirst(index.settings.limit).map(\.id))
            if evicted.contains(record.id) { return nil }
            return try install(staged, record: record, thumbnail: thumbnail, in: &index, evicting: evicted)
        }
    }

    /// Moves the prepared files into place and makes room for them, in one transaction that recovery can finish.
    private func install(_ staged: URL, record: Record, thumbnail: CGImage, in index: inout Index,
                         evicting evicted: Set<UUID>) throws -> Insertion {
        let bytes = try fileSize(staged.appending(path: "image.png")) + fileSize(staged.appending(path: "row.png"))
        let destination = entryDirectory(record.id)
        // The index lock is held, so no sweep can mistake the unlocked folder for a leftover before it is renamed.
        try? FileManager.default.removeItem(at: staged.appending(path: Self.stagingLock))
        try FileManager.default.moveItem(at: staged, to: destination)
        do {
            let settings = index.settings
            try commit(&index, removing: evicted, settings: settings, clearing: false, addedID: record.id)
        } catch {
            // The durable intent may already own the new image after an interrupted final index write, or after
            // every evicted folder was renamed but one couldn't be emptied. Only report a failure when recovery
            // confirms that the new image was not committed.
            guard let existing = try? readIndex() else { throw error }
            guard existing.entries.contains(where: { $0.id == record.id }) else {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            // Recovery kept it only once every evicted image was removed. A later sweep removes the removing- leftover.
            index = existing
            cachedThumbnails.withLock { cache in
                for id in evicted { cache.removeValue(forKey: id) }
            }
        }
        if let version = try? fileVersion(of: thumbnailURL(record.id)) {
            cachedThumbnails.withLock { $0[record.id] = CachedThumbnail(version: version, image: thumbnail) }
        }
        let entry = HistoryEntry(id: record.id, date: record.date, thumbnail: thumbnail, byteCount: bytes, source: record.source)
        return Insertion(entry: entry, evicted: evicted)
    }

    /// How many pixels of the saved picture make one point at the size it had on screen. Pictures saved by earlier builds
    /// have no resolution and count as Retina screenshots. Reads only the picture's header.
    @concurrent
    func pixelsPerPoint(for id: UUID) async -> Double {
        guard let source = CGImageSourceCreateWithURL(imageURL(id) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return 2 }
        guard let resolution = properties[kCGImagePropertyDPIWidth] as? Double, resolution.isFinite, resolution > 0 else { return 2 }
        return resolution / 72
    }

    @concurrent
    func image(for id: UUID) async throws -> CGImage {
        try Task.checkCancellation()
        return try Self.readImage(imageURL(id))
    }

    /// The saved PNG itself, or nil if the image has left history.
    func original(_ id: UUID) throws -> Data? {
        guard try withIndexLock({ try contains(id) }) else { return nil }
        return try Data(contentsOf: imageURL(id), options: .mappedIfSafe)
    }

    @concurrent
    func saveOriginal(_ id: UUID, to url: URL) async throws {
        guard let png = try original(id) else { throw CocoaError(.fileNoSuchFile) }
        try png.write(to: url, options: .atomic)
    }

    /// Moves an image to the top, as if it had just been copied at `date`. Nil if it has left history.
    func promote(_ id: UUID, at date: Date = Date()) throws -> HistoryEntry? {
        try withIndexLock {
            var index = try readIndex()
            guard let position = index.entries.firstIndex(where: { $0.id == id }) else { return nil }
            return try entry(at: position, promotingTo: date, index: &index)
        }
    }

    /// Pins an image at a place among the pinned items, or unpins it. Returns the images that had to go.
    @discardableResult
    func setPin(_ pin: Double?, for id: UUID) throws -> Set<UUID> {
        try withIndexLock {
            var index = try readIndex()
            guard let position = index.entries.firstIndex(where: { $0.id == id && $0.pin != pin }) else { return [] }
            index.entries[position].pin = pin
            // A new picture would wait for an approved trim once there is one picture too many, so the oldest goes now.
            let counted = index.unpinned
            let isOver = pin == nil && counted.count == index.settings.limit + 1
            let evicted = Set(counted.suffix(isOver ? 1 : 0).map(\.id))
            try commit(&index, removing: evicted, settings: index.settings, clearing: false)
            return evicted
        }
    }

    /// The image's text from its saved reading. Until it has one, the text that the search found, in lower case and on one line.
    @concurrent
    func transcript(of id: UUID) async -> String? { await savedText(of: id) ?? transcripts.text(of: id) }

    @concurrent
    func savedText(of id: UUID) async -> String? {
        if case .reading(let reading)? = try? savedReading(for: id) { reading.text } else { nil }
    }

    func indexedTranscriptIDs() throws -> Set<UUID> {
        try transcripts.indexedIDs { FileManager.default.fileExists(atPath: entryDirectory($0).path) }
    }

    func searchTranscriptIDs(_ normalizedQuery: String) throws -> Set<UUID> {
        try transcripts.matches(normalizedQuery)
    }

    func saveNormalizedTranscript(_ normalized: String, for id: UUID, replacing: Bool = false) throws -> TranscriptIndex.WriteResult {
        guard try withIndexLock({ try contains(id) }) else { return .removed }
        // Release the editor's history lock before SQLite I/O. Verify membership again via the
        // immutable entry directory under the search lock, shared with trim/Clear History.
        return try transcripts.save(normalized, id: id, replacing: replacing) {
            FileManager.default.fileExists(atPath: entryDirectory(id).path)
        }
    }

    func transcriptIndexFile() throws -> (bytes: Int64, inode: UInt64?) {
        let info = try fileInfo(atPath: transcripts.url.path)
        return (info?.st_size ?? 0, info?.st_ino)
    }

    func selection(for id: UUID) throws -> SavedSelection {
        try withIndexLock {
            let file = draftURL(id)
            guard try contains(id), let version = try fileVersion(of: file) else { return SavedSelection() }
            return try readSelection(at: file, for: id, version: version)
        }
    }

    // Call under the index lock. A decoding error reaches the caller only after the original is safe.
    private func readSelection(at file: URL, for id: UUID, version: FileVersion) throws -> SavedSelection {
        let data = try Data(contentsOf: file)
        do {
            let draft = try JSONDecoder().decode(SavedSelection.self, from: data)
            validatedDraft.withLock { $0 = (id, version) }
            return draft
        } catch let error as DecodingError {
            let folder = entryDirectory(id)
            var backup = folder.appending(path: "selection-damaged.json")
            if try fileInfo(atPath: backup.path) != nil {
                backup = folder.appending(path: "selection-damaged-\(UUID()).json")
            }
            try FileManager.default.moveItem(at: file, to: backup)
            throw error
        }
    }

    @discardableResult
    func saveSelection(_ draft: SavedSelection, for id: UUID) throws -> DraftSize? {
        let data = try JSONEncoder().encode(draft)
        return try withIndexLock { fd in
            guard try contains(id) else { return nil }
            let file = draftURL(id)
            if let version = try fileVersion(of: file),
               !validatedDraft.withLock({ $0?.id == id && $0?.version == version }) {
                do { _ = try readSelection(at: file, for: id, version: version) }
                catch is DecodingError { /* The original was backed up. */ }
            }
            // Invalidate overlapping size reads before writing. A failed save may cause a
            // harmless retry; a crash cannot leave an undetectable committed edit.
            try invalidateSizeReads(fd)
            try data.write(to: file, options: .atomic)
            if let version = try fileVersion(of: file) { validatedDraft.withLock { $0 = (id, version) } }
            return DraftSize(bytes: try byteCount(for: id), savedAt: .now)
        }
    }

    /// Roughly how long getting an image ready takes, which sets the progress ring's pace: short with a saved reading, and
    /// longer for bigger pictures. It reads only the picture's header.
    func readingEstimate(for id: UUID) -> Double {
        if FileManager.default.fileExists(atPath: readingURL(id).path) { return 0.1 }
        guard let source = CGImageSourceCreateWithURL(imageURL(id) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return 0.5 }
        return min(3, 0.2 + width * height / 1_000_000 * 0.08)
    }

    /// The document reader's saved result for an image, or nil if it has none.
    func savedReading(for id: UUID) throws -> SavedReading.Contents? {
        let file = readingURL(id)
        guard let info = try fileInfo(atPath: file.path) else { return nil }
        guard info.st_size <= SavedReading.fileSizeLimit else { return .unusable }
        return SavedReading.decode(try Data(contentsOf: file))
    }

    /// Saves a document reading in the image's folder while the image is in history. A result that arrives after the image
    /// was deleted or trimmed is dropped, and a file from a newer build is kept.
    func saveReading(_ reading: TextReading, for id: UUID) throws -> DraftSize? {
        try writeReading(SavedReading.encode(reading), for: id)
    }

    /// Legacy table detection can finish after another OCR attempt. Take only its tables, and
    /// only if the saved table layout still matches. Text, links and letter positions come from disk.
    @concurrent
    func saveRecoveredTables(_ tables: [DocumentTable], replacing original: [DocumentTable], for id: UUID) async throws -> DraftSize? {
        guard let version = try fileVersion(of: readingURL(id)),
              case .reading(var latest)? = try savedReading(for: id), latest.tables == original else { return nil }
        latest.tables = tables
        return try writeReading(SavedReading.encode(latest), for: id, replacing: version)
    }

    private func writeReading(_ data: Data, for id: UUID, replacing version: FileVersion? = nil) throws -> DraftSize? {
        try withIndexLock { fd in
            guard try contains(id), FileManager.default.fileExists(atPath: imageURL(id).path) else {
                return nil
            }
            let file = readingURL(id)
            if let version {
                guard try fileVersion(of: file) == version else { return nil }
            } else if let size = try? fileSize(file), size <= SavedReading.fileSizeLimit, let existing = try? Data(contentsOf: file),
               case .newer = SavedReading.decode(existing) { return nil }
            // Like a draft, a new reading changes the entry's size, so invalidate overlapping size reads first.
            try invalidateSizeReads(fd)
            try data.write(to: file, options: .atomic)
            return DraftSize(bytes: try byteCount(for: id), savedAt: .now)
        }
    }

    func currentSize(for id: UUID) throws -> Int64? {
        try withIndexLock { try contains(id) ? byteCount(for: id) : nil }
    }

    func indexedImageIDs() throws -> Set<UUID> {
        try withIndexLock { Set(try readIndex().entries.map(\.id)) }
    }

    // Index writes atomically replace its inode. Repeated keystrokes only stat the index
    // and the active entry's three files, even with thousands of saved images.
    private func contains(_ id: UUID) throws -> Bool {
        try readIndex().entries.contains { $0.id == id }
    }

    private func fileVersion(of url: URL) throws -> FileVersion? {
        guard let info = try fileInfo(atPath: url.path) else { return nil }
        return FileVersion(inode: info.st_ino, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                           size: info.st_size)
    }

    // A token in the existing lock file detects edits by any running copy without
    // rewriting the index. Empty/short tokens from old or interrupted writes self-heal
    // on the next save. Any complete bit pattern works because only equality matters.
    private func draftToken(_ fd: Int32) throws -> UUID? {
        var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let count = withUnsafeMutableBytes(of: &bytes) { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return count == MemoryLayout<uuid_t>.size ? UUID(uuid: bytes) : nil
    }

    /// Writes a new token to the lock file, so a snapshot whose size reads overlap this save reads them again.
    private func invalidateSizeReads(_ fd: Int32) throws {
        var token = UUID().uuid
        let written = withUnsafeBytes(of: &token) { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard written == MemoryLayout<uuid_t>.size else {
            throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
        }
    }

    func settings() throws -> HistorySettings {
        try withIndexLock { try readIndex().settings }
    }

    /// With `ifOverBy`, only a pause that ran out by then is ended. Otherwise the settings stay as they are, as the user may have
    /// resumed in another running copy, or chosen a later end there.
    func setPaused(_ paused: Bool, until end: Date? = nil, ifOverBy date: Date? = nil,
                   clipboard: HistoryClipboardVersion) throws -> HistorySettings {
        try changeSettings {
            let isOver = $0.isPaused && $0.pausedUntil.map { $0 <= date ?? .now } == true
            if date != nil, !isOver { return }
            // A pause that the user ends leaves nothing behind, so that the next copy is saved at once.
            if isOver { ($0.pauseRanOut, $0.clipboardAfterPause) = ($0.pausedUntil, clipboard) }
            $0.isPaused = paused
            $0.pausedUntil = end
            $0.ignoredClipboard = clipboard
        }
    }

    /// 1.0.0 may just have dropped every pin, and the old time with them, which keeps the pictures from going for their age. A new
    /// time would undo that, so the pins that the list shows are put back where they are missing.
    func setKeepTime(_ time: KeepTime, keeping pins: [UUID: Double] = [:]) throws {
        _ = try changeSettings(keeping: pins) { $0.keepTime = time }
    }

    /// This copy isn't collected at the next launch.
    func ignore(_ clipboard: HistoryClipboardVersion?) throws {
        _ = try changeSettings { $0.ignoredClipboard = clipboard }
    }

    private func changeSettings(keeping pins: [UUID: Double] = [:], _ change: (inout HistorySettings) -> Void) throws -> HistorySettings {
        try withIndexLock {
            var index = try readIndex()
            for place in index.entries.indices where index.entries[place].pin == nil {
                index.entries[place].pin = pins[index.entries[place].id]
            }
            var settings = index.settings
            change(&settings)
            index.preferences = settings
            try writeIndex(index)
            return settings
        }
    }

    /// With `keepingSavedLimit`, a limit applies only while it is the one saved now, which another running copy may have changed
    /// since the list was read. Inkpluck asks for that when it removes a picture by itself.
    func apply(_ plan: HistoryChangePlan, clipboard: HistoryClipboardVersion, clipboardWasDelivered: Bool = false,
               requestedAt: HistoryMoment, keepingSavedLimit: Bool = false) throws -> HistoryChangeOutcome {
        try withIndexLock {
            var index = try readIndex()
            if case .limit(let value) = plan.change, !HistorySettings.imageLimits.contains(value) {
                throw CocoaError(value < HistorySettings.imageLimits.lowerBound ? .validationNumberTooSmall : .validationNumberTooLarge)
            }
            let orderedIDs = index.entries.map(\.id)
            var removing = plan.affectedIDs
            if case .remove(let ids) = plan.change {
                // These images were chosen one by one, so it doesn't matter what else changed meanwhile.
                guard ids.isSubset(of: Set(orderedIDs)) else { return .targetsMissing }
            } else if case .expire(let cutoff, let kept) = plan.change {
                // Which ones are old is decided here, as another running copy may have pinned one, or the user copied one
                // again, since the list was read.
                removing = Set(index.entries.filter { $0.pin == nil && $0.date < cutoff }.map(\.id)).subtracting(kept)
                guard !removing.isEmpty else { return .applied }
            } else {
                let pinned = Set(index.entries.filter { $0.pin != nil }.map(\.id))
                var change = plan.change
                if keepingSavedLimit, case .limit = change { change = .limit(index.settings.limit) }
                let current = change.plan(for: orderedIDs, pinned: pinned)
                guard current == plan else { return .stale(current) }
            }
            var settings = index.settings
            let clearing: Bool
            switch plan.change {
            case .limit(let limit):
                settings.limit = limit
                clearing = false
            case .remove, .clear:
                clearing = plan.affectedIDs.count == index.entries.count
                if clearing { settings.clearedAt = requestedAt }
                // A delivered batch can contain removed images. An undelivered version
                // may still publish a new image, which a partial clear must preserve.
                if clearing || clipboardWasDelivered { settings.ignoredClipboard = clipboard }
            case .expire:
                // Old images going is never a clear, also when all of them go, as a clear refuses a copy that is on its way.
                // An old one that is still on the clipboard mustn't come back at the next launch.
                clearing = false
                if clipboardWasDelivered { settings.ignoredClipboard = clipboard }
            }
            try commit(&index, removing: removing, settings: settings, clearing: clearing)
            return .applied
        }
    }

    private func commit(_ index: inout Index, removing ids: Set<UUID>, settings: HistorySettings,
                        clearing: Bool, addedID: UUID? = nil) throws {
        if clearing {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            let indexed = Set(index.entries.map(\.id))
            // The index that a repair set aside still lists the pictures from before it, with their dates and where they came from.
            let abandoned = names.filter {
                Self.isLeftover($0) || $0.hasPrefix(Self.setAsideIndex) || entryID(named: $0).map(indexed.contains) == false
            }
            if let error = removeLeftovers(abandoned) { throw error }
        }
        // Check all candidates before deleting any. A Finder-locked file must remain
        // represented in Settings so the user can unlock it and retry.
        for id in ids {
            let folder = entryDirectory(id)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            try ensureRemovable(folder)
        }
        if !ids.isEmpty {
            // Keep all original records in this durable intent. A failure to write it must
            // leave every image intact. A restart can reconcile each subsequent unlink.
            index.pendingRemoval = RemovalIntent(ids: ids, settingsAfterRemoval: settings,
                                                 clearing: clearing, addedID: addedID)
            try writeIndex(index)
            try transcripts.removing(ids, clear: clearing) {
                // Once renamed, an image counts as removed, so an interrupted deletion can't keep a half-deleted folder.
                var renamed: [URL] = []
                for id in ids {
                    let folder = entryDirectory(id)
                    guard FileManager.default.fileExists(atPath: folder.path) else { continue }
                    let removing = directory.appending(path: "removing-\(id.uuidString)", directoryHint: .isDirectory)
                    if FileManager.default.fileExists(atPath: removing.path) { try FileManager.default.removeItem(at: removing) }
                    try FileManager.default.moveItem(at: folder, to: removing)
                    renamed.append(removing)
                }
                for folder in renamed { try FileManager.default.removeItem(at: folder) }
            }
            index.pendingRemoval = nil
        } else if clearing {
            try transcripts.removing([], clear: true) {}
        }
        index.preferences = settings
        index.entries.removeAll { ids.contains($0.id) }
        try writeIndex(index)
        if !ids.isEmpty {
            cachedThumbnails.withLock { cache in
                for id in ids { cache.removeValue(forKey: id) }
            }
        }
    }

    private func ensureRemovable(_ folder: URL) throws {
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in [folder] + children {
            let values = try file.resourceValues(forKeys: [.isUserImmutableKey, .isSystemImmutableKey])
            if values.isUserImmutable == true || values.isSystemImmutable == true {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    /// A folder a new image's files are prepared in, with the lock that marks it as in use.
    private struct Staging {
        let folder: URL
        let lock: Int32
    }

    private static let stagingLock = ".lock"

    /// Staging and removal folders hold a full-size image. A crash or a kill can leave one behind.
    private static func isLeftover(_ name: String) -> Bool { name.hasPrefix("staging-") || name.hasPrefix("removing-") }

    /// How a repair names the index that it can't read. It is kept until the pictures are cleared, as it holds their old dates
    /// and pins.
    private static let setAsideIndex = "index-damaged-"

    /// Prepares new files inside the history folder, on the same volume, so installing them stays a rename and Clear History
    /// reaches a leftover. It is created and locked under the index lock, so a sweep never sees it unlocked.
    private func makeStaging() throws -> Staging {
        try withIndexLock {
            let folder = directory.appending(path: "staging-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let lock = open(folder.appending(path: Self.stagingLock).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                if lock >= 0 { close(lock) }
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            return Staging(folder: folder, lock: lock)
        }
    }

    private func discard(_ staging: Staging) {
        try? FileManager.default.removeItem(at: staging.folder)
        close(staging.lock)
    }

    /// Call with the index lock held. A staging folder whose lock another running copy holds is still being prepared.
    private func removeLeftovers(_ names: [String]) -> (any Error)? {
        var firstError: (any Error)?
        for name in names {
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            var lock: Int32 = -1
            defer { if lock >= 0 { close(lock) } }
            do {
                if name.hasPrefix("staging-") {
                    lock = open(folder.appending(path: Self.stagingLock).path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
                    if lock >= 0 {
                        if flock(lock, LOCK_EX | LOCK_NB) != 0 {
                            if errno == EWOULDBLOCK { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    } else if errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                try FileManager.default.removeItem(at: folder)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Another copy may have removed it between the snapshot's scan and this lock.
                continue
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        return firstError
    }

    /// Whether a copied text or file may be saved. Another running copy may have paused saving. If that can't be told, nothing is
    /// saved. Reading the settings can wait for the history's lock, so the copy is judged by when it was noticed.
    func accepts(_ copy: HistoryClipboardVersion, noticedAt date: Date) -> Bool {
        (try? accepts(settings(), copy, .now, noticedAt: date)) == true
    }

    /// The writer can reach a copy long after it was noticed, so it is judged by when that was.
    private func accepts(_ settings: HistorySettings, _ clipboard: HistoryClipboardVersion?, _ submitted: HistoryMoment,
                         noticedAt date: Date) -> Bool {
        if let cleared = settings.clearedAt, submitted.boot == cleared.boot, submitted.uptime <= cleared.uptime { return false }
        guard let clipboard else { return true }
        return !settings.refuses(clipboard, noticedAt: date) && settings.ignoredClipboard != clipboard
    }

    private func fileSize(_ url: URL) throws -> Int64 { try fileSize(atPath: url.path) }

    private func fileSize(atPath path: String) throws -> Int64 {
        try fileInfo(atPath: path)?.st_size ?? 0
    }

    private func fileInfo(atPath path: String) throws -> stat? {
        var info = stat()
        guard stat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info
    }

    private func byteCount(for id: UUID) throws -> Int64 {
        try fileSize(imageURL(id)) + fileSize(thumbnailURL(id)) + fileSize(draftURL(id)) +
            fileSize(readingURL(id))
    }

    private func entryDirectory(_ id: UUID) -> URL {
        directory.appending(path: "entry-\(id.uuidString)", directoryHint: .isDirectory)
    }

    private func entryID(named name: String) -> UUID? {
        guard name.hasPrefix("entry-") else { return nil }
        return UUID(uuidString: String(name.dropFirst("entry-".count)))
    }

    private func storedThumbnail(for id: UUID, lockForRepair: Bool = false) throws -> CGImage {
        let target = thumbnailURL(id)
        if let version = try? fileVersion(of: target) {
            if let image = cachedThumbnails.withLock({ cache in
                cache[id].flatMap { $0.version == version ? $0.image : nil }
            }) { return image }
            if let image = try? Self.readImage(target) {
                // A concurrent atomic replacement must not label the old pixels with the new version.
                if (try? fileVersion(of: target)) == version {
                    cachedThumbnails.withLock { $0[id] = CachedThumbnail(version: version, image: image) }
                }
                return image
            }
        }
        let regenerated = try Self.thumbnail(of: imageURL(id))
        // An unwritable thumbnail cache can still be displayed from the retained source.
        if lockForRepair {
            // Encode off-lock. Publish atomically only if a concurrent Clear/trim kept this ID.
            let data = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, regenerated, nil)
                if CGImageDestinationFinalize(destination) {
                    try? withIndexLock {
                        guard try contains(id) else { return }
                        try (data as Data).write(to: target, options: .atomic)
                    }
                }
            }
        } else {
            try? Self.writePNG(regenerated, to: target)
        }
        return regenerated
    }

    private func imageURL(_ id: UUID) -> URL { entryDirectory(id).appending(path: "image.png") }
    private func thumbnailURL(_ id: UUID) -> URL { entryDirectory(id).appending(path: "row.png") }
    private func draftURL(_ id: UUID) -> URL { entryDirectory(id).appending(path: "selection.json") }
    private func readingURL(_ id: UUID) -> URL { entryDirectory(id).appending(path: SavedReading.fileName) }

    private func readIndex() throws -> Index {
        guard let version = try fileVersion(of: indexURL) else {
            // Without an index, existing image folders cannot safely be classified as orphans.
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if names.contains(where: { entryID(named: $0) != nil }) { throw Self.damaged("The history index is missing.") }
            return Index()
        }
        if let known = remembered.withLock({ $0 }), known.version == version { return known.index }
        var index: Index
        do { index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL)) }
        catch is DecodingError { throw Self.damaged("The history index can’t be read.") }
        if let limit = index.limit { index.preferences?.limit = limit }
        // Only an edited or damaged index repeats an ID. Keep its first record; the shared folder stays.
        var seen = Set<UUID>()
        let count = index.entries.count
        index.entries.removeAll { !seen.insert($0.id).inserted }
        let recovered = index.pendingRemoval != nil || index.entries.count != count
        if let intent = index.pendingRemoval {
            let removed = intent.ids.filter { !FileManager.default.fileExists(atPath: entryDirectory($0).path) }
            index.entries.removeAll { removed.contains($0.id) }
            if removed.count == intent.ids.count {
                index.preferences = intent.settingsAfterRemoval
            } else if let added = intent.addedID {
                // Quota eviction failed. Keep the earlier image and discard the staged addition.
                let folder = entryDirectory(added)
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
                index.entries.removeAll { $0.id == added }
            } else if intent.clearing {
                index.preferences = intent.settingsAfterRemoval
            }
            index.pendingRemoval = nil
        }
        let limits = HistorySettings.imageLimits
        let oldLimit = index.settings.limit
        if !limits.contains(oldLimit) {
            index.preferences?.limit = min(max(oldLimit, limits.lowerBound), limits.upperBound)
        }
        // Recovery and preference migration also work in memory on a read-only volume.
        if recovered || !limits.contains(oldLimit) { try? writeIndex(index) }
        else { remembered.withLock { $0 = (version, index) } }
        return index
    }

    private static func damaged(_ reason: String) -> CocoaError {
        CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: reason])
    }

    /// The saved images are intact, but the list that describes them is not.
    static func needsRepair(_ error: any Error) -> Bool { (error as? CocoaError)?.code == .fileReadCorruptFile }

    /// Rebuild a missing or unreadable index from the saved image folders. Every folder keeps its row, even
    /// when its image can't be decoded, so ordinary orphan cleanup has nothing to remove.
    @concurrent
    func repairIndex(stopping: @Sendable () -> Bool = { false }) async throws {
        func isDamaged() throws -> Bool {
            do { _ = try readIndex() } catch where Self.needsRepair(error) { return true }
            return false
        }
        let found = try withIndexLock { () -> [UUID] in
            guard try isDamaged() else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap(entryID).filter { id in
                // Keep a folder that can't be listed. Only an empty one has nothing to lose.
                (try? FileManager.default.contentsOfDirectory(atPath: entryDirectory(id).path))?.isEmpty != true
            }
        }
        // Hashing decodes each image, so keep it outside the lock.
        var index = Index()
        for id in found {
            if stopping() { throw CancellationError() }
            let image = imageURL(id)
            let created = try? FileManager.default.attributesOfItem(atPath: image.path)[.creationDate] as? Date
            let fingerprint = (try? Self.readImage(image)).flatMap { try? Self.fingerprint($0) }
            index.entries.append(Record(id: id, date: created ?? .distantPast, fingerprint: fingerprint ?? "unreadable-\(id)"))
        }
        index.sortByRecency()
        // The saved limit is gone. Use the smallest usual one that keeps every recovered image.
        let limit = [HistorySettings().limit, 50, 100].first { $0 >= found.count } ?? found.count
        // The previous collection preference is also lost. Only an explicit resume may capture again.
        index.preferences = HistorySettings(limit: min(limit, HistorySettings.imageLimits.upperBound), isPaused: true)
        try withIndexLock {
            // Another running copy may have repaired the index first.
            guard try isDamaged() else { return }
            if try fileInfo(atPath: indexURL.path) != nil {
                let aside = "\(Self.setAsideIndex)\(Int(Date().timeIntervalSince1970)).json"
                try FileManager.default.moveItem(at: indexURL, to: directory.appending(path: aside))
            }
            try writeIndex(index)
        }
    }

    private func writeIndex(_ index: Index) throws {
        var index = index
        index.limit = nil
        if index.entries.contains(where: { $0.pin != nil }) {
            var settings = index.settings
            index.limit = settings.limit
            settings.limit = HistorySettings.limitForOlderVersions
            index.preferences = settings
        }
        // Forgotten first, so that whatever a write that fails leaves behind is read again.
        remembered.withLock { $0 = nil }
        try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
        // As the next read would decode it, unless that read has a removal to finish or a limit to correct.
        if let limit = index.limit { index.preferences?.limit = limit }
        guard index.pendingRemoval == nil, HistorySettings.imageLimits.contains(index.settings.limit),
              let version = try? fileVersion(of: indexURL) else { return }
        remembered.withLock { $0 = (version, index) }
    }

    private func existingEntry(_ fingerprint: String, promotingTo date: Date?, from source: CopySource?,
                               index: inout Index) throws -> HistoryEntry? {
        guard let position = index.entries.firstIndex(where: { $0.fingerprint == fingerprint }) else { return nil }
        return try entry(at: position, promotingTo: date, from: source, index: &index)
    }

    private func entry(at position: Int, promotingTo date: Date?, from source: CopySource? = nil,
                       index: inout Index) throws -> HistoryEntry {
        var record = index.entries[position]
        let thumbnail = try storedThumbnail(for: record.id)
        if let date = date.map({ Self.date($0, onTopOf: index.newest) }), date > record.date {
            record.date = date
            record.source = .updated(record.source, by: source)
            index.entries[position] = record
            index.sortByRecency()
            try writeIndex(index)
        }
        return HistoryEntry(id: record.id, date: record.date, thumbnail: thumbnail, byteCount: try byteCount(for: record.id),
                            pin: record.pin, source: record.source)
    }

    // Separate app launches and store instances can share the directory. Only short filesystem
    // transactions hold this lock; full-size decoding, hashing and compression run outside it.
    private func withIndexLock<T>(_ body: () throws -> T) throws -> T {
        try withIndexLock { _ in try body() }
    }

    private func withIndexLock<T>(_ body: (Int32) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withFileLock(directory.appending(path: ".lock"), body)
    }

    private static func writePNG(_ image: CGImage, to url: URL, pixelsPerPoint: Double? = nil) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Earlier builds saved no resolution. Writing one, also 72 for an ordinary picture, tells new images from old ones.
        let resolution = pixelsPerPoint.map { [kCGImagePropertyDPIWidth: 72 * $0, kCGImagePropertyDPIHeight: 72 * $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, resolution)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func readImage(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    /// Two pixels for each point a row shows, as on a Retina screen: a picture 140 by 56 points at most, a strip at least 28
    /// points high and a long page 46 points wide, with the rest cut off. Rounded up, as ImageIO can round the short side down.
    private static func thumbnail(of url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Double, let height = size[kCGImagePropertyPixelHeight] as? Double
        else { throw CocoaError(.fileReadCorruptFile) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: min(height > 2 * width ? 92 * height / width
                : max(min(280, 112 * width / height), 112, 56 * width / height), 2000).rounded(.up),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    private static func fingerprint(_ image: CGImage) throws -> String {
        // The same pixels can arrive as PNG, TIFF, or an image file with a different row stride.
        let stride = image.width * 4
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = context.data else { throw CocoaError(.fileReadCorruptFile) }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var hash = SHA256()
        hash.update(data: Data("\(image.width)x\(image.height):".utf8))
        withExtendedLifetime(context) {
            hash.update(data: Data(bytesNoCopy: buffer, count: stride * image.height, deallocator: .none))
        }
        return Data(hash.finalize()).base64EncodedString()
    }
}

/// Runs `body` while holding an exclusive lock on `file`, which is created if needed. Others locking the same file wait.
func withFileLock<T>(_ file: URL, _ body: (Int32) throws -> T) throws -> T {
    let descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    while flock(descriptor, LOCK_EX) != 0 {
        if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    return try body(descriptor)
}
