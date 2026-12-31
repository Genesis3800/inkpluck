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
    private let onImage: (Int, ImageImport.Input, CopySource?, _ noticed: Date) -> Void
    private let onCopy: (_ skipped: Int) -> Void
    private let onAccessChange: (NSPasteboard.AccessBehavior) -> Void
    /// Reads a copied text or files.
    private let captureClip: (NSPasteboard) -> ClipCapture?
    private let onClip: (ClipCapture, CopySource?, _ version: Int, _ noticed: Date) -> Void
    /// A copy from an excluded app, which the next launch mustn't save either.
    private let onExcluded: (Int) -> Void
    /// Any other copy made while Inkpluck runs. The next launch may save its pictures.
    private let onNoticed: (Int) -> Void
    /// Where a copy made now would come from. macOS doesn't tell which app copied something.
    private let currentSource: () -> CopySource?
    /// Whether the app in front is one whose copies are never saved. That also counts while Inkpluck's window is open over it.
    private let isExcluded: () -> Bool
    /// Letting go of it stops it too, so it never outlives the monitor.
    private var polling: (any DispatchSourceTimer)?
    private var previousAccess: NSPasteboard.AccessBehavior?
    private var seenVersion: Int?
    /// When that copy was first seen. The app that copied can take a while to hand it over.
    private var noticed = Date.distantPast
    private var examinedVersion: Int?
    /// The copy that was delivered or left out for good. It is never read again.
    private(set) var settled: Int?
    private var wasExcluded = false
    private var lastSource: CopySource?
    /// Where the copy on the clipboard was made.
    private var source: CopySource?
    private var checking = false
    var paused = false
    var suspendedForUpdate = false
    var ignoredVersion: HistoryClipboardVersion?
    var historyLimit = HistorySettings().limit

    init(
        pasteboard: NSPasteboard,
        onImage: @escaping (Int, ImageImport.Input, CopySource?, _ noticed: Date) -> Void,
        onCopy: @escaping (_ skipped: Int) -> Void,
        onAccessChange: @escaping (NSPasteboard.AccessBehavior) -> Void,
        captureClip: @escaping (NSPasteboard) -> ClipCapture? = { _ in nil },
        onClip: @escaping (ClipCapture, CopySource?, _ version: Int, _ noticed: Date) -> Void = { _, _, _, _ in },
        onExcluded: @escaping (Int) -> Void = { _ in },
        onNoticed: @escaping (Int) -> Void = { _ in },
        currentSource: @escaping () -> CopySource? = { nil },
        isExcluded: @escaping () -> Bool = { false }
    ) {
        self.pasteboard = pasteboard
        self.onImage = onImage
        self.onCopy = onCopy
        self.onAccessChange = onAccessChange
        self.captureClip = captureClip
        self.onClip = onClip
        self.onExcluded = onExcluded
        self.onNoticed = onNoticed
        self.currentSource = currentSource
        self.isExcluded = isExcluded
    }

    func start() {
        guard polling == nil else { return }
        // One timer that repeats, as a new sleep before every check would wake other threads too. It doesn't go by the Mac's
        // clock: if that were set back, the timer would wait until the old time came round again.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.checkNow() }
        timer.resume()
        polling = timer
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
        let isExcluded = isExcluded(), currentSource = currentSource()
        defer { (wasExcluded, lastSource) = (isExcluded, currentSource) }
        if version != seenVersion {
            // Nobody knows where a copy from before the launch was made.
            source = seenVersion == nil ? nil : lastSource ?? currentSource
            if seenVersion != nil, !isExcluded, !wasExcluded { onNoticed(version) }
            seenVersion = version
            noticed = .now
            // The app that copied is in front now, or it was at the last check. It may not be once the copy can be read.
            if isExcluded || wasExcluded { settled = version; onExcluded(version) }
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
        if let ignoredVersion, ignoredVersion == HistoryClipboardVersion(pasteboard, version: version) {
            // For good, as the settings read next can have an older number from another running copy.
            settled = version
            return
        }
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
        if let clip { onClip(clip, source, version, noticed) }
        // History puts new captures at the top. Deliver the first copied item last.
        for input in inputs.reversed() { onImage(version, input, source, noticed) }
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
