import Darwin
import Foundation
import SQLite3
import Synchronization

/// A rebuildable, on-device cache of original OCR. Keep queries off the history lock used by editors.
struct TranscriptIndex: Sendable {
    enum WriteResult { case inserted, existing, replaced, removed }

    struct CacheReset: LocalizedError {
        var errorDescription: String? { "The screenshot search index needs to be rebuilt." }
    }

    let directory: URL
    var url: URL { directory.appending(path: "search-v1.sqlite") }

    static func normalize(_ text: String) -> String {
        withFewerMarks(text).folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Unicode's limit for the marks on one letter in a stream-safe text. Foundation takes a time that grows with the square
    /// of a longer run of marks of different kinds, such as accents above and below, to prepare it.
    static let mostMarks = 30

    /// The text with at most `mostMarks` marks after each letter. A text without longer runs is returned as it is.
    static func withFewerMarks(_ text: String) -> String {
        // Marks all come at U+0300 or later, which UTF-8 begins with a byte of 0xCC or more. Most texts are passed at once.
        guard text.utf8.contains(where: { $0 >= 0xCC }) else { return text }
        var run = 0
        func isKept(_ scalar: Unicode.Scalar) -> Bool {
            run = isMark(scalar) ? run + 1 : 0
            return run <= mostMarks
        }
        if text.unicodeScalars.allSatisfy(isKept) { return text }
        run = 0
        return String(text.unicodeScalars.filter(isKept))
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value >= 0x300 else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// Where a search's words are in a text, found as the search finds them: in any case, across spaces and line breaks, and
    /// however an accent is written.
    static func ranges(of query: String, in text: String, limit: Int = .max) -> [NSRange] {
        guard let pattern = pattern(for: normalize(query)) else { return [] }
        var ranges: [NSRange] = []
        pattern.enumerateMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) { match, _, stop in
            if let match { ranges.append(match.range) }
            if ranges.count == limit || Task.isCancelled { stop.pointee = true }
        }
        return ranges
    }

    /// The last search's pattern. Every row on view asks for the same one, and making it takes long for a long search.
    private static let lastPattern = Mutex<(query: String, pattern: NSRegularExpression?)?>(nil)

    private static func pattern(for query: String) -> NSRegularExpression? {
        if let last = lastPattern.withLock({ $0 }), last.query == query { return last.pattern }
        let words = query.split(separator: " ").map { word in
            word.map { letter in
                let composed = NSRegularExpression.escapedPattern(for: String(letter))
                let decomposed = NSRegularExpression.escapedPattern(for: String(letter).decomposedStringWithCanonicalMapping)
                return composed.utf8.elementsEqual(decomposed.utf8) ? composed : "(?:\(composed)|\(decomposed))"
            }.joined()
        }
        let pattern = words.isEmpty ? nil
            : try? NSRegularExpression(pattern: words.joined(separator: "\\s+") + "(?![\\u0300-\\u036F])", options: .caseInsensitive)
        lastPattern.withLock { $0 = (query, pattern) }
        return pattern
    }

    func indexedIDs(keeping exists: (UUID) -> Bool) throws -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let indexed = try readIDs(query: nil)
            // An older Inkpluck can remove images without knowing about the search cache.
            let orphans = indexed.filter { !exists($0) }
            if !orphans.isEmpty { try removeRows(orphans, clear: orphans.count == indexed.count) }
            return indexed.subtracting(orphans)
        }
    }

    func matches(_ query: String) throws -> Set<UUID> {
        guard !query.isEmpty, FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            return try readIDs(query: query)
        }
    }

    /// One image's text as the search keeps it.
    func text(of id: UUID) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? withLock { try Database(url).text(of: id) }
    }

    private func readIDs(query: String?) throws -> Set<UUID> {
        do { return try Database(url).ids(query: query) }
        catch let error as Database.Failure where error.isCorrupt {
            try discardDatabase()
            throw CacheReset()
        }
    }

    /// Adds an image's text. With `replacing`, text already stored for it is replaced: the document reader's text then takes
    /// the place of Live Text's. Older builds only ever add, so two running builds never undo each other.
    func save(_ text: String, id: UUID, replacing: Bool = false, ifPresent: () -> Bool) throws -> WriteResult {
        try withLock {
            guard ifPresent() else { return .removed }
            do { return try Database(url).insert(text, id: id, replacing: replacing) }
            catch let error as Database.Failure where error.isCorrupt {
                try discardDatabase()
                throw CacheReset()
            }
        }
    }

    /// Serialize cache deletion and removal of the corresponding image directories with OCR commits.
    func removing(_ ids: Set<UUID>, clear: Bool, removeImages: () throws -> Void) throws {
        try withLock {
            try removeRows(ids, clear: clear)
            try removeImages()
        }
    }

    private func removeRows(_ ids: Set<UUID>, clear: Bool) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if clear {
            try discardDatabase()
        } else {
            // A cache that can't be changed must not block removing images. Discarding it still removes their text.
            do { try Database(url).remove(ids) }
            catch { try discardDatabase() }
        }
    }

    private func discardDatabase() throws {
        // All connections are scoped to one operation and use SQLite's rollback journal.
        for path in [url.path + "-journal", url.path] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try withFileLock(directory.appending(path: ".search-lock")) { _ in try body() }
    }

    private final class Database {
        struct Failure: Error {
            let code: Int32
            var isCorrupt: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }
        }

        private let handle: OpaquePointer

        init(_ url: URL) throws {
            let new = !FileManager.default.fileExists(atPath: url.path)
            var opened: OpaquePointer?
            let status = sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
            guard status == SQLITE_OK, let opened else {
                sqlite3_close(opened)
                throw Failure(code: status)
            }
            handle = opened
            // FULL auto-vacuum gives disk space back on eviction; secure_delete also clears free cells.
            // CREATE IF NOT EXISTS recovers a file left empty by an interrupted first save.
            if new { try execute("PRAGMA page_size=1024; PRAGMA auto_vacuum=FULL") }
            try execute("PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS transcript (id TEXT PRIMARY KEY, body TEXT NOT NULL)")
        }

        deinit { sqlite3_close(handle) }

        private func execute(_ sql: String) throws {
            let result = sqlite3_exec(handle, sql, nil, nil, nil)
            guard result == SQLITE_OK else { throw Failure(code: result) }
        }

        private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
            var statement: OpaquePointer?
            let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            guard result == SQLITE_OK, let statement else { throw Failure(code: result) }
            defer { sqlite3_finalize(statement) }
            return try body(statement)
        }

        private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
            let result = sqlite3_bind_text64(statement, index, value, UInt64(value.utf8.count),
                                             unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
            guard result == SQLITE_OK else { throw Failure(code: result) }
        }

        private func finish(_ statement: OpaquePointer) throws {
            let result = sqlite3_step(statement)
            guard result == SQLITE_DONE else { throw Failure(code: result) }
        }

        func insert(_ text: String, id: UUID, replacing: Bool) throws -> WriteResult {
            let existed = replacing ? try contains(id) : false
            let sql = replacing
                ? "INSERT INTO transcript (id, body) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET body = excluded.body WHERE transcript.body IS NOT excluded.body"
                : "INSERT INTO transcript (id, body) VALUES (?, ?) ON CONFLICT(id) DO NOTHING"
            return try withStatement(sql) { statement in
                try bind(id.uuidString, at: 1, to: statement)
                try bind(text, at: 2, to: statement)
                try finish(statement)
                guard sqlite3_changes(handle) == 1 else { return .existing }
                return existed ? .replaced : .inserted
            }
        }

        private func contains(_ id: UUID) throws -> Bool {
            try withStatement("SELECT 1 FROM transcript WHERE id = ?") { statement in
                try bind(id.uuidString, at: 1, to: statement)
                let result = sqlite3_step(statement)
                guard result == SQLITE_ROW || result == SQLITE_DONE else { throw Failure(code: result) }
                return result == SQLITE_ROW
            }
        }

        func text(of id: UUID) throws -> String? {
            try withStatement("SELECT body FROM transcript WHERE id = ?") { statement in
                try bind(id.uuidString, at: 1, to: statement)
                guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                return sqlite3_column_text(statement, 0).map { String(cString: $0) }
            }
        }

        func ids(query: String?) throws -> Set<UUID> {
            // Both inputs are normalized UTF-8. A literal byte search avoids counting Unicode
            // character positions that the list never uses.
            if query != nil { try execute("PRAGMA mmap_size=16777216") }
            let sql = query == nil ? "SELECT id FROM transcript"
                : "SELECT id FROM transcript WHERE instr(CAST(body AS BLOB), CAST(? AS BLOB)) > 0"
            return try withStatement(sql) { statement in
                if let query { try bind(query, at: 1, to: statement) }
                var ids: Set<UUID> = []
                var result = sqlite3_step(statement)
                while result == SQLITE_ROW {
                    if let raw = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: raw)) {
                        ids.insert(id)
                    }
                    result = sqlite3_step(statement)
                }
                guard result == SQLITE_DONE else { throw Failure(code: result) }
                return ids
            }
        }

        func remove(_ ids: Set<UUID>) throws {
            try execute("BEGIN IMMEDIATE")
            // Closing this connection rolls back if any deletion fails.
            try withStatement("DELETE FROM transcript WHERE id = ?") { statement in
                for id in ids {
                    sqlite3_reset(statement)
                    try bind(id.uuidString, at: 1, to: statement)
                    try finish(statement)
                }
            }
            try execute("COMMIT")
        }
    }
}
