import AppKit
import Observation

@MainActor
func makeInkpluckUpdater() -> (any UpdateChecking)? {
    #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
    return InkpluckUpdates()
    #else
    // Ad-hoc Release builds have no Team ID for Hardened Runtime library validation.
    return nil
    #endif
}

#if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
import Sparkle

@MainActor @Observable
final class InkpluckUpdates: NSObject, UpdateChecking, @MainActor SPUStandardUserDriverDelegate {
    private(set) var canCheck = false
    private(set) var automaticChecks = false
    private(set) var updateAvailable = false

    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self
    )
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init?(bundle: Bundle = .main) {
        let info = bundle.infoDictionary
        guard let feed = info?["SUFeedURL"] as? String, let url = URL(string: feed), url.host != nil,
              let key = info?["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32 else { return nil }
        #if DEBUG
        guard url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return nil }
        #else
        guard url.scheme == "https" else { return nil }
        #endif
        super.init()
    }

    func start() {
        controller.startUpdater()
        let updater = controller.updater
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            }
        ]
    }

    private func refresh() {
        canCheck = controller.updater.canCheckForUpdates
        automaticChecks = controller.updater.automaticallyChecksForUpdates
    }

    func setAutomaticChecks(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
        refresh()
    }

    func check() { controller.checkForUpdates(nil) }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false // The panel offers the update without interrupting the current app or text edit.
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        updateAvailable = !state.userInitiated
    }

    func standardUserDriverWillFinishUpdateSession() { updateAvailable = false }
}
#endif
