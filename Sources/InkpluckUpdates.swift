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
    @ObservationIgnored private let reminders: UpdateReminders
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var startupError: Error?
    /// A check asked for while Sparkle couldn't start one: after Try Again, or during one of its brief scheduling probes.
    @ObservationIgnored private var checkPending = false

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
        // The driver keeps its delegate weakly, so this object holds it.
        reminders = UpdateReminders()
        driver = InkpluckUpdateDriver(hostBundle: bundle, delegate: reminders)
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: driver)
        driver.owner = self
        reminders.owner = self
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
        if canCheck, checkPending {
            checkPending = false
            updater.checkForUpdates()
        }
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard startupError == nil else { return }
        updater.automaticallyChecksForUpdates = enabled
        refresh()
    }

    /// Checks now. With an update already found, Sparkle brings its update window to the front instead of checking again.
    func check() {
        if let error = startupError {
            NSAlert(error: error).runModal()
        } else if updater.canCheckForUpdates {
            updater.checkForUpdates()
        } else {
            checkPending = true
        }
    }

    fileprivate func finishCycle(retry: Bool) {
        if retry { checkPending = true }
        refresh()
    }

    func acknowledgeUpdate() {
        didJustUpdate = false
    }

    fileprivate func willInstall(build: String) {
        UserDefaults.standard.set(build, forKey: Self.expectedBuildKey)
    }
}

/// Sparkle's gentle reminders for a menu-bar app: an update found by a scheduled check shows as an arrow in the
/// panel's toolbar instead of a window, unless Inkpluck is in front right after the user's own action.
@MainActor
private final class UpdateReminders: NSObject, @MainActor SPUStandardUserDriverDelegate {
    weak var owner: InkpluckUpdates?

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                            andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus && NSApp.isActive
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        guard !state.userInitiated else { return }
        owner?.availableUpdate = UpdateOffer(build: update.versionString, displayVersion: update.displayVersionString)
    }

    func standardUserDriverWillFinishUpdateSession() {
        owner?.availableUpdate = nil
    }
}

/// Sparkle drives permission, checking, downloading, verification and installation, with its standard windows.
/// Inkpluck saves the editor and pauses capture right before it relaunches.
@MainActor
private final class InkpluckUpdateDriver: SPUStandardUserDriver, @MainActor SPUUpdaterDelegate {
    weak var owner: InkpluckUpdates?
    private var retryAfterError = false
    private var authorizedBuild: String?
    private var finishingEditor = false

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.showUpdateFound(with: item, state: state) { [weak self] choice in
            guard let self, choice == .install, !item.isInformationOnlyUpdate else {
                reply(choice)
                return
            }
            authorizedBuild = item.versionString
            if state.stage == .installing {
                // Resuming a prepared installation relaunches without showReady(toInstallAndRelaunch:). If saving fails,
                // the update stays ready to install on quit; skipping here would skip the version.
                finishEditorAndInstall(reply, otherwise: .dismiss)
            } else {
                reply(.install)
            }
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) { owner?.availableUpdate = nil }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // The user can turn off automatic checks after Sparkle schedules its timer.
        if updateCheck == .updatesInBackground, !updater.automaticallyChecksForUpdates {
            throw CocoaError(.userCancelled)
        }
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.showReady { [weak self] choice in
            if choice == .install, let self {
                // At this stage, skipping cancels the prepared installation, including install on quit.
                self.finishEditorAndInstall(reply, otherwise: .skip)
            } else {
                reply(choice)
            }
        }
    }

    private func finishEditorAndInstall(_ reply: @escaping (SPUUserUpdateChoice) -> Void, otherwise: SPUUserUpdateChoice) {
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
                reply(otherwise)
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
