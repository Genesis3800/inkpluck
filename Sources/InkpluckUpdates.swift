#if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
import AppKit
import Observation
import Sparkle

@MainActor @Observable
final class InkpluckUpdates: UpdateChecking {
    private(set) var canCheck = false
    private(set) var automaticChecks = false
    fileprivate(set) var availableUpdate: String?
    private(set) var didJustUpdate: Bool

    @ObservationIgnored var finishEditingForRelaunch: ((@escaping @MainActor (Result<Void, any Error>) -> Void) -> Void)?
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
        // Ask shared caches to revalidate the /latest/ redirect and feed as well as bypassing Sparkle's local cache.
        updater.httpHeaders = ["Cache-Control": "no-cache"]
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
            openAlert { NSAlert(error: error).runModal() }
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

    /// Sparkle can install a prepared update when the app exits without asking it to relaunch.
    func checkpointForQuit(_ completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        driver.checkpointForQuit(completion)
    }

    func acknowledgeUpdate() {
        didJustUpdate = false
    }

    fileprivate func willInstall(build: String) {
        UserDefaults.standard.set(build, forKey: Self.expectedBuildKey)
    }
}

/// Sparkle's gentle reminders for a menu-bar app: an update found by a scheduled check shows as an arrow in the
/// clipboard window's bottom bar instead of a window, unless Inkpluck is in front right after the user's own action.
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
        owner?.availableUpdate = update.displayVersionString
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
    private var recheck = UpdateOfferRecheck()
    private var loadedSignedFeed = false
    private var authorizedBuild: String?
    private var installationStage = UpdateInstallationStage.idle
    private let editorCheckpoint = UpdateEditorCheckpoint()

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage == .installing {
            installationStage = .ready(item.versionString)
            authorizedBuild = item.versionString
        }
        let respond: (SPUUserUpdateChoice) -> Void = { [weak self] choice in
            if choice == .skip, state.stage == .installing { self?.beginCancellingPreparedBuild() }
            reply(choice)
        }
        let offer = UpdateArtifact(fileURL: item.fileURL, properties: item.propertiesDictionary as NSDictionary)
        let freshOffer = loadedSignedFeed && state.stage == .notDownloaded
        // Dismissing a resumed offer can leave an installer armed or a downloaded archive queued.
        // Skip discards both. The subsequent manual check clears Sparkle's skipped-version preference.
        let discard: SPUUserUpdateChoice = freshOffer ? .dismiss : .skip
        switch recheck.evaluate(offer, freshSignedCheck: freshOffer && state.userInitiated) {
        case .install where !item.isInformationOnlyUpdate:
            authorizedBuild = item.versionString
            super.dismissUpdateInstallation()
            respond(.install)
            return
        case .reject:
            if state.stage == .installing { beginCancellingPreparedBuild() }
            let error = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.appcastParseError.rawValue),
                                userInfo: [NSLocalizedDescriptionKey: "The current signed update offer could not be confirmed."])
            showUpdaterError(error) { respond(discard) }
            return
        default:
            break
        }
        super.showUpdateFound(with: item, state: state) { [weak self] choice in
            guard let self, choice == .install, !item.isInformationOnlyUpdate else {
                respond(choice)
                return
            }
            recheck.request(offer)
            respond(discard)
        }
    }

    // Sparkle calls this for a newly fetched appcast, never for a resumed download or installation.
    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        // A fresh appcast also means Sparkle found no prepared installer to resume.
        installationStage = .idle
        loadedSignedFeed = appcast.signingValidationStatus == .succeeded
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) { owner?.availableUpdate = nil }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // The user can turn off automatic checks after Sparkle schedules its timer.
        if updateCheck == .updatesInBackground, !updater.automaticallyChecksForUpdates {
            throw CocoaError(.userCancelled)
        }
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        if authorizedBuild == item.versionString { installationStage = .extracting(item.versionString) }
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if let authorizedBuild { installationStage = .ready(authorizedBuild) }
        super.showReady { [weak self] choice in
            if choice == .install, let self {
                // At this stage, skipping cancels the prepared installation, including install on quit.
                self.editorCheckpoint.save(start: self.saveEditor) { saved in
                    if !saved { self.beginCancellingPreparedBuild() }
                    reply(saved ? .install : .skip)
                }
            } else {
                if choice == .skip { self?.beginCancellingPreparedBuild() }
                reply(choice)
            }
        }
    }

    func checkpointForQuit(_ completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        if installationStage == .cancelling {
            completion(false)
            return true
        }
        guard let owner else { return false }
        return editorCheckpoint.checkpointForQuit(preparedBuild: installationStage.buildOnQuit, start: saveEditor,
                                                  recordBuild: owner.willInstall, reply: completion)
    }

    private func saveEditor(_ reply: @escaping UpdateEditorCheckpoint.Reply) {
        guard let finish = owner?.finishEditingForRelaunch else {
            reply(false)
            return
        }
        finish { [self] result in
            switch result {
            case .success:
                reply(true)
            case .failure(let error):
                reply(false)
                // AppKit waits for the answer to Quit in a run loop of its own. Were the alert open in there, quitting again would
                // end the app at once, without saving anything.
                RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { self.showSaveError(error) } }
            }
        }
    }

    private func resumeEditor() {
        if editorCheckpoint.reset() { owner?.resumeAfterFailedRelaunch?() }
    }

    private func beginCancellingPreparedBuild() {
        guard installationStage != .cancelling else { return }
        installationStage = .cancelling
        resumeEditor()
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

    /// Sparkle's “You’re up to date!”.
    override func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        openAlert { super.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement) }
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        resumeEditor()
        let details = error as NSError
        let locationErrors: [SUError] = [.runningFromDiskImageError, .runningTranslocated]
        if details.domain == SUSparkleErrorDomain, locationErrors.contains(where: { Int($0.rawValue) == details.code }) {
            // Retrying from the same read-only location cannot work. Sparkle explains how to move the app.
            openAlert { super.showUpdaterError(error, acknowledgement: acknowledgement) }
            return
        }
        super.dismissUpdateInstallation()
        let alert = NSAlert()
        alert.messageText = authorizedBuild == nil ? "Couldn’t check for updates" : "Couldn’t install the update"
        alert.informativeText = [details.localizedDescription, details.localizedRecoverySuggestion]
            .compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        openAlert { [self] in
            NSApp.activate()
            retryAfterError = alert.runModal() == .alertFirstButtonReturn
            acknowledgement()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // Dismissing Ready keeps the installer armed across cycles. A failed or
        // skipped installation retires it. An unrelated check can end separately.
        switch installationStage {
        case .cancelling, .extracting:
            installationStage = .idle
        case .ready(let build) where error != nil && authorizedBuild == build:
            installationStage = .idle
        default:
            break
        }
        authorizedBuild = nil
        // A successful relaunch terminates this process. A completed cycle here can resume capture.
        resumeEditor()
        loadedSignedFeed = false
        let retry = recheck.finishCycle() || retryAfterError
        retryAfterError = false
        owner?.finishCycle(retry: retry)
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        updateItem.isInformationOnlyUpdate
    }
}
#endif
