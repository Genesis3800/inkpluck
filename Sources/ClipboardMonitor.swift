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
    private let onImage: (Int, ImageImport.Input, CopySource?) -> Void
    private let onCopy: (_ skipped: Int) -> Void
    private let onAccessChange: (NSPasteboard.AccessBehavior) -> Void
    /// Reads a copied text or files.
    private let captureClip: (NSPasteboard) -> ClipCapture?
    private let onClip: (ClipCapture, CopySource?) -> Void
    /// A copy from an excluded app, which the next launch mustn't save either.
    private let onExcluded: (Int) -> Void
    /// The app in front. macOS doesn't tell which app copied something.
    private let frontApp: () -> CopySource?
    /// Whether copies from this app are never saved.
    private let isExcluded: (CopySource) -> Bool
    private var polling: Task<Void, Never>?
    private var previousAccess: NSPasteboard.AccessBehavior?
    private var seenVersion: Int?
    private var examinedVersion: Int?
    /// The copy that was delivered, or left out because of the app it came from. It is never read again.
    private(set) var settled: Int?
    private var lastFrontApp: CopySource?
    /// The app that is taken for the one that made the copy on the clipboard.
    private var source: CopySource?
    private var checking = false
    var paused = false
    var suspendedForUpdate = false
    var ignoredVersion: HistoryClipboardVersion?
    var historyLimit = HistorySettings().limit

    init(
        pasteboard: NSPasteboard,
        onImage: @escaping (Int, ImageImport.Input, CopySource?) -> Void,
        onCopy: @escaping (_ skipped: Int) -> Void,
        onAccessChange: @escaping (NSPasteboard.AccessBehavior) -> Void,
        captureClip: @escaping (NSPasteboard) -> ClipCapture? = { _ in nil },
        onClip: @escaping (ClipCapture, CopySource?) -> Void = { _, _ in },
        onExcluded: @escaping (Int) -> Void = { _ in },
        frontApp: @escaping () -> CopySource? = { nil },
        isExcluded: @escaping (CopySource) -> Bool = { _ in false }
    ) {
        self.pasteboard = pasteboard
        self.onImage = onImage
        self.onCopy = onCopy
        self.onAccessChange = onAccessChange
        self.captureClip = captureClip
        self.onClip = onClip
        self.onExcluded = onExcluded
        self.frontApp = frontApp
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
        let frontApp = frontApp()
        defer { lastFrontApp = frontApp }
        if version != seenVersion {
            // The app that copied was in front at the last check, or it is now. It may not be once the copy can be read.
            let apps = [lastFrontApp, frontApp].compactMap(\.self)
            // Of a copy from before the launch, nobody knows.
            source = seenVersion == nil ? nil : apps.first
            seenVersion = version
            if apps.contains(where: isExcluded) { settled = version; onExcluded(version) }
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
        guard version != examinedVersion, version != settled else { return }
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
        settled = version
        onCopy(skipped)
        let isRemote = pasteboard.types?.contains { $0.rawValue == CopySource.otherDevice.rawValue } == true
        let source = isRemote ? .otherDevice : source
        if let clip { onClip(clip, source) }
        // History puts new captures at the top. Deliver the first copied item last.
        for input in inputs.reversed() { onImage(version, input, source) }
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
