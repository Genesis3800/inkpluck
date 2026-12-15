import AppKit
import Observation

/// The copied texts, links, colours and files, newest first. Pictures stay in ImageHistory.
@MainActor
@Observable
final class ClipHistory {
    private(set) var clips: [Clip] = []
    private(set) var notice: String?
    private(set) var usedBytes: Int64 = 0
    private(set) var isReady = false

    init(store: ClipStore) {}

    /// Reads the saved clips.
    func start() {}
    /// Saves what was copied. The same thing copied again moves to the top instead of appearing twice. Beyond `limit` the
    /// oldest clips that aren't pinned go.
    func add(_ capture: ClipCapture, at date: Date, limit: Int) {}
    /// Puts a clip back on the clipboard. Returns false if it can't, as when its file is missing.
    func copy(_ id: UUID, plain: Bool, to pasteboard: NSPasteboard) async -> Bool { false }
    /// The whole text, or nil for files.
    func text(of id: UUID) -> String? { nil }
    /// Replaces a clip's text, without formatting.
    func edit(_ id: UUID, text: String) {}
    func setPin(_ pin: Double?, for id: UUID) {}
    func remove(_ ids: Set<UUID>) {}
    /// Applies a lower limit at once. Pinned clips stay.
    func trim(to limit: Int) {}
    /// The clips whose whole text or file names contain the query, which TranscriptIndex.normalize has prepared.
    func matches(_ normalizedQuery: String) async -> Set<UUID> { [] }
    /// The clip's files as they are now, in order. Finding them can touch the disk, so it happens off the main thread.
    func fileStates(of id: UUID) async -> [FileState] { [] }
    /// Waits for saves still on their way, for quitting.
    func finish() async {}
}
