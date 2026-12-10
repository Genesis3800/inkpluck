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
    private let onCopy: (_ saved: Int, _ skipped: Int) -> Void
    private let onAccessChange: (NSPasteboard.AccessBehavior) -> Void
    private let accessBehavior: (NSPasteboard) -> NSPasteboard.AccessBehavior
    private var polling: Task<Void, Never>?
    private var previousAccess: NSPasteboard.AccessBehavior?
    private var examinedVersion: Int?
    private(set) var deliveredVersion: Int?
    private var checking = false
    var paused = false
    var suspendedForUpdate = false
    var ignoredVersion: HistoryClipboardVersion?
    var historyLimit = HistorySettings().limit

    init(
        pasteboard: NSPasteboard,
        onImage: @escaping (Int, ImageImport.Input) -> Void,
        onCopy: @escaping (_ saved: Int, _ skipped: Int) -> Void,
        onAccessChange: @escaping (NSPasteboard.AccessBehavior) -> Void,
        accessBehavior: @escaping (NSPasteboard) -> NSPasteboard.AccessBehavior = { $0.accessBehavior }
    ) {
        self.pasteboard = pasteboard
        self.onImage = onImage
        self.onCopy = onCopy
        self.onAccessChange = onAccessChange
        self.accessBehavior = accessBehavior
    }

    func start() {
        guard polling == nil else { return }
        polling = Task(name: "Watch for copied images") { [weak self] in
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
        guard !checking, !suspendedForUpdate else { return }
        checking = true
        defer { checking = false }
        let access = accessBehavior(pasteboard)
        if access != previousAccess {
            previousAccess = access
            examinedVersion = nil
            onAccessChange(access)
        }
        // A first programmatic read of an image establishes the app's entry in System Settings.
        // Once the user has chosen Ask, background polling must not repeatedly prompt.
        guard !paused, access == .alwaysAllow || access == .default else { return }
        let version = pasteboard.changeCount
        guard version != examinedVersion, version != deliveredVersion else { return }
        if let ignoredVersion, ignoredVersion == HistoryClipboardVersion(pasteboard, version: version) { return }
        // An owner may have cleared the pasteboard but not yet advertised its new representations.
        guard pasteboard.types?.isEmpty == false else { return }
        examinedVersion = version
        let (inputs, skipped) = ImageImport.historyInputs(from: pasteboard, limit: min(Self.batchLimit, historyLimit))
        guard !inputs.isEmpty, pasteboard.changeCount == version else { return }
        deliveredVersion = version
        onCopy(inputs.count, skipped)
        // History puts new captures at the top. Deliver the first copied item last.
        for input in inputs.reversed() { onImage(version, input) }
    }

    func requestAccess() {
        switch accessBehavior(pasteboard) {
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
