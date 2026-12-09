#if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
import AppKit
import Observation
import Sparkle

@MainActor @Observable
final class InkpluckUpdates: UpdateChecking {
    private(set) var canCheck = false
    private(set) var automaticChecks = false
    fileprivate(set) var availableUpdate: UpdateOffer?
    private(set) var didJustUpdate: Bool

    @ObservationIgnored var prepareForRelaunch: (() throws -> Void)?
    @ObservationIgnored var finishEditingForRelaunch: (() async throws -> Void)?
    @ObservationIgnored var resumeAfterFailedRelaunch: (() -> Void)?
    @ObservationIgnored private let updater: SPUUpdater
    @ObservationIgnored private let driver: InkpluckUpdateDriver
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var startupError: Error?

    private enum UserRequest { case check, install(String) }
    @ObservationIgnored private var queuedRequest: UserRequest?

    private static let expectedBuildKey = "InkpluckExpectedUpdateBuild"

    init?(bundle: Bundle = .main) {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.host != nil, url.user == nil, url.password == nil,
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else { return nil }
        #if DEBUG
        guard url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return nil }
        #else
        guard url.scheme == "https" else { return nil }
        #endif

        let expected = UserDefaults.standard.string(forKey: Self.expectedBuildKey)
        let matchedBuild = expected != nil && expected == bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        didJustUpdate = matchedBuild
        if expected != nil { UserDefaults.standard.removeObject(forKey: Self.expectedBuildKey) }
        driver = InkpluckUpdateDriver(hostBundle: bundle, delegate: nil)
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: driver)
        driver.owner = self
    }

    func start() {
        guard observations.isEmpty && startupError == nil else { return }
        // An old Sparkle preference can otherwise override the feed embedded in this build.
        _ = updater.clearFeedURLFromUserDefaults()
        do {
            try updater.start()
        } catch {
            // A misconfigured official build should explain itself when the user asks for an update.
            startupError = error
            canCheck = true
            return
        }
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            },
            updater.observe(\.sessionInProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            }
        ]
        refresh()
    }

    private func refresh() {
        canCheck = updater.canCheckForUpdates
        automaticChecks = updater.automaticallyChecksForUpdates
        // Sparkle also opens brief scheduling sessions which do not finish an update cycle.
        if canCheck, !updater.sessionInProgress, let next = queuedRequest {
            queuedRequest = nil
            request(next)
        }
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard startupError == nil else { return }
        updater.automaticallyChecksForUpdates = enabled
        refresh()
    }

    func check() {
        if let error = startupError {
            NSAlert(error: error).runModal()
        } else {
            request(.check)
        }
    }

    func installOfferedUpdate(build: String) {
        request(.install(build))
    }

    private func request(_ request: UserRequest) {
        if updater.sessionInProgress {
            // A manual check may focus Sparkle's existing dialog. An install always needs its own recheck.
            if case .check = request, availableUpdate == nil, updater.canCheckForUpdates {
                updater.checkForUpdates()
            } else {
                queuedRequest = request
            }
            return
        }
        if case .install(let build) = request { driver.requestedBuild = build }
        updater.checkForUpdates()
    }

    fileprivate func finishCycle(retry: Bool) {
        if retry { queuedRequest = .check }
        refresh()
    }

    func acknowledgeUpdate() {
        didJustUpdate = false
    }

    fileprivate func willInstall(build: String) {
        UserDefaults.standard.set(build, forKey: Self.expectedBuildKey)
    }
}

/// Sparkle drives permission, checking, downloading, verification and installation.
/// Inkpluck keeps a discovered release in its toolbar until the user chooses to install.
@MainActor
private final class InkpluckUpdateDriver: SPUStandardUserDriver, @MainActor SPUUpdaterDelegate {
    weak var owner: InkpluckUpdates?
    private var retryAfterError = false
    fileprivate var requestedBuild: String?
    private var authorizedBuild: String?
    private var finishingEditor = false

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard !item.isInformationOnlyUpdate else {
            requestedBuild = nil
            setOffer(nil)
            super.showUpdateFound(with: item, state: state, reply: reply)
            return
        }
        super.dismissUpdateInstallation()
        setOffer(item)
        // A toolbar click authorizes a specific build. Rechecking may find a different one.
        let confirmed = state.userInitiated && requestedBuild == item.versionString
        requestedBuild = nil
        guard confirmed || (state.userInitiated && confirmInstall(of: item)) else {
            reply(.dismiss)
            return
        }
        guard saveEditor() else {
            reply(state.stage == .installing ? .skip : .dismiss)
            return
        }
        setOffer(nil)
        authorizedBuild = item.versionString
        if state.stage == .installing {
            // Resuming a prepared installation bypasses showReady(toInstallAndRelaunch:).
            finishEditorAndInstall(reply)
        } else {
            reply(.install)
        }
    }

    private func setOffer(_ item: SUAppcastItem?) {
        owner?.availableUpdate = item.map { UpdateOffer(build: $0.versionString, displayVersion: $0.displayVersionString) }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) { setOffer(nil) }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // The user can turn off automatic checks after Sparkle schedules its timer.
        if updateCheck == .updatesInBackground, !updater.automaticallyChecksForUpdates {
            throw CocoaError(.userCancelled)
        }
    }

    private func confirmInstall(of item: SUAppcastItem) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Inkpluck \(item.displayVersionString) is available"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        alert.informativeText = "You’re using \(version). Your current edit will be saved before Inkpluck relaunches."
        alert.addButton(withTitle: "Install and Relaunch")
        alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if authorizedBuild != nil {
            finishEditorAndInstall(reply)
        } else {
            super.showReady { [weak self] choice in
                if choice == .install, let self {
                    self.finishEditorAndInstall(reply)
                } else {
                    reply(choice)
                }
            }
        }
    }

    private func finishEditorAndInstall(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        Task { @MainActor in
            finishingEditor = true
            do {
                if let finish = owner?.finishEditingForRelaunch {
                    try await finish()
                } else {
                    try owner?.prepareForRelaunch?()
                }
                reply(.install)
            } catch {
                resumeEditor()
                showSaveError(error)
                reply(.skip) // At this stage, cancel the prepared installation, including install on quit.
            }
        }
    }

    private func resumeEditor() {
        guard finishingEditor else { return }
        finishingEditor = false
        owner?.resumeAfterFailedRelaunch?()
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        authorizedBuild = item.versionString
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        if let build = authorizedBuild { owner?.willInstall(build: build) }
    }

    private func saveEditor() -> Bool {
        do {
            try owner?.prepareForRelaunch?()
            return true
        } catch {
            showSaveError(error)
            return false
        }
    }

    private func showSaveError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t save your edit"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        resumeEditor()
        let details = error as NSError
        let locationErrors: [SUError] = [.runningFromDiskImageError, .runningTranslocated]
        if details.domain == SUSparkleErrorDomain, locationErrors.contains(where: { Int($0.rawValue) == details.code }) {
            // Retrying from the same read-only location cannot work. Sparkle explains how to move the app.
            super.showUpdaterError(error, acknowledgement: acknowledgement)
            return
        }
        super.dismissUpdateInstallation()
        let alert = NSAlert()
        alert.messageText = authorizedBuild == nil ? "Couldn’t check for updates" : "Couldn’t install the update"
        alert.informativeText = [details.localizedDescription, details.localizedRecoverySuggestion]
            .compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        NSApp.activate()
        retryAfterError = alert.runModal() == .alertFirstButtonReturn
        acknowledgement()
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        requestedBuild = nil
        authorizedBuild = nil
        // A successful relaunch terminates this process. A completed cycle here can resume capture.
        resumeEditor()
        let retry = retryAfterError
        retryAfterError = false
        owner?.finishCycle(retry: retry)
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        updateItem.isInformationOnlyUpdate
    }
}
#endif
