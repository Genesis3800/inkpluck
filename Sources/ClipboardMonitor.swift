import AppKit

extension HistoryClipboardVersion {
    @MainActor
    init(_ pasteboard: NSPasteboard, version: Int? = nil) {
        self.init(board: pasteboard.name.rawValue, boot: HistoryMoment.bootSession, version: version ?? pasteboard.changeCount)
    }
}

/// Polling the ownership count is enough while the pasteboard hasn't changed. This lives as long as the app.
@MainActor
final class ClipboardMonitor {
    /// One copy can be a whole folder of photos. It must not replace the history.
    private static let batchLimit = 5

    private let pasteboard: NSPasteboard
    private let onImage: (Int, ImageImport.Input) -> Void
    private let onCopy: (_ skipped: Int) -> Void
    private let onAccessChange: (NSPasteboard.AccessBehavior) -> Void
    /// Reads a copied text or files.
    private let captureClip: (NSPasteboard) -> ClipCapture?
    private let onClip: (Int, ClipCapture) -> Void
    /// A copy without pictures is done with, so the next launch needn't look at it again.
    private let onSettled: (Int) -> Void
    /// Whether the app in front is one whose copies are never saved.
    private let isExcluded: () -> Bool
    private var polling: Task<Void, Never>?
    private var previousAccess: NSPasteboard.AccessBehavior?
    private var seenVersion: Int?
    private var examinedVersion: Int?
    /// The copy that was delivered, or left out because of the app it came from. It is never read again.
    private(set) var settled: (version: Int, hasPictures: Bool)?
    private var checking = false
    var paused = false
    var suspendedForUpdate = false
    var ignoredVersion: HistoryClipboardVersion?
    var historyLimit = HistorySettings().limit

    init(
        pasteboard: NSPasteboard,
        onImage: @escaping (Int, ImageImport.Input) -> Void,
        onCopy: @escaping (_ skipped: Int) -> Void,
        onAccessChange: @escaping (NSPasteboard.AccessBehavior) -> Void,
        captureClip: @escaping (NSPasteboard) -> ClipCapture? = { _ in nil },
        onClip: @escaping (Int, ClipCapture) -> Void = { _, _ in },
        onSettled: @escaping (Int) -> Void = { _ in },
        isExcluded: @escaping () -> Bool = { false }
    ) {
        self.pasteboard = pasteboard
        self.onImage = onImage
        self.onCopy = onCopy
        self.onAccessChange = onAccessChange
        self.captureClip = captureClip
        self.onClip = onClip
        self.onSettled = onSettled
        self.isExcluded = isExcluded
    }

    func start() {
        guard polling == nil else { return }
        polling = Task(name: "Watch for copies") { [weak self] in
            while self != nil {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkNow()
            }
        }
        checkNow()
    }

    func stop() {
        polling?.cancel()
        polling = nil
    }

    func checkNow() {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let version = pasteboard.changeCount
        if version != seenVersion {
            seenVersion = version
            // The app that copied is still in front. It may not be once the copy can be read.
            if isExcluded() { settled = (version, hasPictures: false); onSettled(version) }
        }
        guard !suspendedForUpdate else { return }
        let access = pasteboard.accessBehavior
        if access != previousAccess {
            previousAccess = access
            examinedVersion = nil
            onAccessChange(access)
        }
        // A first programmatic read of an image establishes the app's entry in System Settings.
        // Once the user has chosen Ask, background polling must not repeatedly prompt.
        guard !paused, access == .alwaysAllow || access == .default else { return }
        guard version != examinedVersion, version != settled?.version else { return }
        if let ignoredVersion, ignoredVersion == HistoryClipboardVersion(pasteboard, version: version) { return }
        // An owner may have cleared the pasteboard but not yet advertised its new representations.
        guard pasteboard.types?.isEmpty == false else { return }
        examinedVersion = version
        guard !ImageImport.isPrivate(pasteboard) else { return }
        let (inputs, skipped) = ImageImport.historyInputs(from: pasteboard, limit: min(Self.batchLimit, historyLimit))
        let clip = captureClip(pasteboard)
        guard clip != nil || !inputs.isEmpty else { return }
        // Reading can take a moment. A newer copy waits for the next check, and one marked private meanwhile isn't saved.
        guard pasteboard.changeCount == version, !ImageImport.isPrivate(pasteboard) else { return }
        settled = (version, hasPictures: !inputs.isEmpty)
        if let clip { onClip(version, clip) }
        guard !inputs.isEmpty else { return onSettled(version) }
        onCopy(skipped)
        // History puts new captures at the top. Deliver the first copied item last.
        for input in inputs.reversed() { onImage(version, input) }
    }

    func requestAccess() {
        switch pasteboard.accessBehavior {
        case .ask, .alwaysDeny:
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Pasteboard") {
                NSWorkspace.shared.open(url)
            }
        case .default, .alwaysAllow:
            examinedVersion = nil
            checkNow()
        @unknown default:
            break
        }
    }
}
