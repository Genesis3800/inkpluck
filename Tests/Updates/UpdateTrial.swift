import AppKit
import Sparkle

/// Compiled only into the two disposable smoke-test bundles, never into Inkpluck.
@MainActor
enum UpdateTrial {
    static let defaults = UserDefaults.standard
    static let directory = URL.applicationSupportDirectory.appending(path: "SparkleTrial", directoryHint: .isDirectory)
    static let board = NSPasteboard.withUniqueName()
    private static var schedulingProbe: NSKeyValueObservation?
    private static var skippedFromManualCheck = false
    private static var checkedAgainAfterSkip = false
    private static var beforeReady: (() throws -> Void)?
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    static var edited: String { trial.hasPrefix("automatic-") ? "" : "WAY · Key" }

    static func makeModel() -> PanelModel {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--trial"), args.indices.contains(i + 1), version == "17" {
            // Each trial starts from fresh preferences in this disposable bundle's container. Opening the same
            // trial again keeps them, as a second launch of the app would.
            if defaults.string(forKey: "InkpluckTrial") != args[i + 1], let domain = Bundle.main.bundleIdentifier {
                defaults.removePersistentDomain(forName: domain)
            }
            defaults.set(args[i + 1], forKey: "InkpluckTrial")
        }
        return PanelModel(pasteboard: board, historyStore: HistoryStore(directory: historyFolder))
    }

    static var trial: String { defaults.string(forKey: "InkpluckTrial") ?? "missing" }
    /// The scenario, without the trial's unique suffix.
    static var mode: String { String(trial[..<(trial.lastIndex(of: "-") ?? trial.endIndex)]) }
    static var testsOrdinaryQuit: Bool { mode.hasPrefix("quit-") }
    static var historyFolder: URL { directory.appending(path: trial, directoryHint: .isDirectory) }
    static func log(_ text: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: trial + ".log")
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((text + "\n").utf8))
    }

    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func wait(_ label: String, seconds: Int = 60, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for " + label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func run(_ model: PanelModel, _ updates: InkpluckUpdates?) async {
        do {
            guard let updates else { throw Failure("Updates are unconfigured") }
            try log("Opened build \(version ?? "?") PID \(ProcessInfo.processInfo.processIdentifier)")
            model.opened()
            if version == "17" {
                try await runOldBuild(model, updates)
            } else if version == "18" {
                guard updates.didJustUpdate else { throw Failure("Missing successful update confirmation") }
                try await verifyHistory(model)
                if testsOrdinaryQuit {
                    try log("An ordinary open after Quit restored the prepared update and the last edit")
                    try log("PASS")
                    NSApp.terminate(nil)
                    return
                }
                defaults.set(false, forKey: "SUEnableAutomaticChecks")
                updates.start()
                try await wait("manual menu enabled after relaunch") { updates.canCheck }
                guard updates.availableUpdate == nil, !updateWindowVisible else {
                    throw Failure("An update is still offered after the relaunch: " + windowDescriptions())
                }
                expectCurrentVersion(updates)
                updates.check()
            } else { throw Failure("Unexpected trial build") }
        } catch {
            fail(error)
        }
    }

    private static func runOldBuild(_ model: PanelModel, _ updates: InkpluckUpdates) async throws {
        if mode == "permission" {
            try await permission(updates)
            return
        }
        let scheduled = ["automatic", "withdrawn", "remind-later", "offer-outage", "offer-invalid", "offer-changed",
                         "tampered", "skip", "checks-off"].contains(mode) || testsOrdinaryQuit
        if mode == "manual" || (scheduled && mode != "checks-off") { try await prepareHistory(model) }
        defaults.set(scheduled, forKey: "SUEnableAutomaticChecks")
        defaults.set(true, forKey: "SUHasLaunchedBefore")
        defaults.set(Date.distantPast, forKey: "SULastCheckTime")
        defaults.set("http://127.0.0.1:1/obsolete.xml", forKey: "SUFeedURL")
        switch mode {
        case "manual": try await manual(model, updates)
        case "automatic", "withdrawn", "remind-later", "offer-outage", "offer-invalid", "offer-changed",
             "tampered", "skip", "quit-ready", "quit-ready-save-failure", "quit-before-ready":
            try await scheduledFind(model, updates)
        case "failure", "invalid-feed": try await failure(updates)
        case "disk-image": try await diskImage(updates)
        case "checks-off": try await checksOff(updates)
        default: throw Failure("Unknown trial " + trial)
        }
    }

    /// A manual check shows Sparkle's window. Skip This Version, then a manual check shows the version again because
    /// Sparkle forgets skips for checks the user asks for. The edit made at Ready to Install must survive the relaunch.
    private static func manual(_ model: PanelModel, _ updates: InkpluckUpdates) async throws {
        updates.start()
        try await wait("manual menu enabled") { updates.canCheck }
        observeWindows(until: "0.8.18 offered by a manual check") {
            guard let install = findButton("Install Update"), let skip = findButton("Skip This Version"),
                  try offerShown(version: "0.8.18") else { return false }
            guard findButton("Remind Me Later") == nil else {
                throw Failure("Remind Me Later is shown while automatic checks are off")
            }
            guard updates.availableUpdate == nil else { throw Failure("A manual check showed the toolbar arrow") }
            if !skippedFromManualCheck {
                try log("Sparkle's window offered 0.8.18 with its Markdown notes and without Remind Me Later")
                skippedFromManualCheck = true
                skip.performClick(nil)
                try log("Skip This Version after a manual check")
                perform {
                    try await wait("the session to end after Skip This Version") { sessionEnded(updates) }
                    checkedAgainAfterSkip = true
                    try log("Manual check after skipping 0.8.18")
                    updates.check()
                }
                return false
            }
            guard checkedAgainAfterSkip else { return false }
            try log("The manual check offered the skipped 0.8.18 again")
            install.performClick(nil)
            try log("Install Update")
            relaunchWhenReady(model)
            return true
        }
        try log("Manual Check for Updates")
        updates.check()
    }

    /// A scheduled check shows only the toolbar arrow. The arrow's check() brings Sparkle's window for that update
    /// to the front without checking again.
    private static func scheduledFind(_ model: PanelModel, _ updates: InkpluckUpdates) async throws {
        let started = ContinuousClock.now
        updates.start()
        try await wait("scheduled update indicator") { updates.availableUpdate != nil }
        guard updates.availableUpdate == "0.8.18" else {
            throw Failure("The arrow offers the wrong version")
        }
        guard !updateWindowVisible else { throw Failure("A scheduled check opened a window: " + windowDescriptions()) }
        try log("Scheduled check showed only the arrow for 0.8.18")
        observeWindows(until: "the found update's window") {
            guard let install = findButton("Install Update"), let skip = findButton("Skip This Version"),
                  findButton("Remind Me Later") != nil, try offerShown(version: "0.8.18") else { return false }
            try log("check() brought up Sparkle's window for 0.8.18 with its Markdown notes")
            switch mode {
            case "withdrawn", "offer-outage", "offer-invalid", "offer-changed":
                try finalizeEdit(model)
                try log("Clicking Install on the original offer with its original DMG still hosted")
                expectRefusedOffer(model, updates)
                install.performClick(nil)
            case "remind-later":
                findButton("Remind Me Later")?.performClick(nil)
                try log("Remind Me Later")
                perform { try await checkAfterWithdrawal(updates) }
            case "skip":
                skip.performClick(nil)
                try log("Skip This Version")
                perform { try await findNewerAfterSkip(updates, started: started) }
            case "quit-before-ready":
                beforeReady = {
                    guard findButton("Install and Relaunch") == nil else { throw Failure("Ready appeared too early") }
                    try log("Withheld Ready after Sparkle prepared its helper")
                    try quitWhileReady(model)
                }
                install.performClick(nil)
            case "tampered":
                try finalizeEdit(model)
                install.performClick(nil)
                try log("Install Update")
                expectRefusedArchive(model)
            default:
                install.performClick(nil)
                try log("Install Update")
                relaunchWhenReady(model)
            }
            return true
        }
        try log("Opening the found update from the arrow")
        updates.check()
    }

    private static func expectRefusedOffer(_ model: PanelModel, _ updates: InkpluckUpdates) {
        var receivedFeedback = false
        observeWindows(until: "the fresh check to reject the original offer") {
            if findButton("Install and Relaunch") != nil {
                throw Failure("The obsolete or unverified offer reached Ready to Install")
            }
            if mode == "offer-changed", try offerShown(version: "0.8.19"),
               let skip = findButton("Skip This Version") {
                receivedFeedback = true
                try log("A newer offer requires its own approval")
                skip.performClick(nil)
                return false
            }
            if (mode == "offer-outage" || mode == "offer-invalid"), findButton("Try Again") != nil,
               let cancel = findButton("Cancel"), windowDescriptions().localizedCaseInsensitiveContains("check for updates") {
                if mode == "offer-invalid", !windowDescriptions().localizedCaseInsensitiveContains("signed") {
                    throw Failure("Expected a signed-feed verification error: " + windowDescriptions())
                }
                receivedFeedback = true
                try log("Fresh feed error: " + windowDescriptions())
                cancel.performClick(nil)
                return false
            }
            if mode == "withdrawn", let close = findButton("OK"), windowDescriptions().localizedCaseInsensitiveContains("up to date") {
                receivedFeedback = true
                try log("Offer feedback: " + windowDescriptions())
                close.performClick(nil)
                return false
            }
            guard receivedFeedback, sessionEnded(updates), updates.availableUpdate == nil else { return false }
            model.copy(all: false)
            guard version == "17", model.selectionText == edited, board.string(forType: .string) == edited else {
                throw Failure("The rejected install lost the open edit")
            }
            // The server also verifies the fresh feed request and zero DMG requests.
            try log("PASS")
            NSApp.terminate(nil)
            return true
        }
    }

    private static func checkAfterWithdrawal(_ updates: InkpluckUpdates) async throws {
        try await wait("the arrow to clear after Remind Me Later") { updates.availableUpdate == nil }
        guard !updateWindowVisible else { throw Failure("The update window stayed open: " + windowDescriptions()) }
        try log("Remind Me Later cleared the arrow")
        try await wait("the session to end after Remind Me Later") { sessionEnded(updates) }
        try log("Manual check after the release was withdrawn")
        expectCurrentVersion(updates)
        updates.check()
    }

    /// Background checks no longer offer a skipped version, but they offer a newer one with the arrow alone.
    private static func findNewerAfterSkip(_ updates: InkpluckUpdates, started: ContinuousClock.Instant) async throws {
        let updater = updates.trialUpdater
        try await wait("the session to end after Skip This Version") {
            updates.availableUpdate == nil && sessionEnded(updates)
        }
        updater.checkForUpdatesInBackground()
        guard updater.sessionInProgress else { throw Failure("Sparkle ignored the first background check") }
        try await wait("a background check after skipping") { sessionEnded(updates) }
        guard updates.availableUpdate == nil, !updateWindowVisible else {
            throw Failure("A background check offered the skipped version")
        }
        try log("A background check found nothing to offer after skipping 0.8.18")
        // Sparkle may open a window for an app in front within 3 s of starting. Only the arrow may appear after that.
        try await Task.sleep(until: started + .seconds(4))
        updater.checkForUpdatesInBackground()
        guard updater.sessionInProgress else { throw Failure("Sparkle ignored the second background check") }
        try await wait("the arrow for a newer version") { updates.availableUpdate != nil }
        guard updates.availableUpdate == "0.8.19" else {
            throw Failure("The arrow offers the wrong version after skipping")
        }
        guard !updateWindowVisible else { throw Failure("A background check opened a window: " + windowDescriptions()) }
        try log("A background check showed only the arrow for the newer 0.8.19")
        try log("PASS")
        NSApp.terminate(nil)
    }

    private static func expectRefusedArchive(_ model: PanelModel) {
        observeWindows(until: "damaged archive to be refused") {
            guard let cancel = findButton("Cancel"), findButton("Try Again") != nil,
                  windowDescriptions().localizedCaseInsensitiveContains("install the update") else {
                return false
            }
            guard model.selectionText == edited && model.fragments.map(\.span.text) == ["WAY", "KEY"] else {
                throw Failure("The rejected update lost the active selection")
            }
            model.copy(all: false)
            guard board.string(forType: .string) == edited else { throw Failure("Copy after refusal differs") }
            try log("Rejected damaged archive: " + windowDescriptions())
            cancel.performClick(nil)
            try log("PASS")
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return true
        }
    }

    /// Fresh preferences: Sparkle doesn't ask on the first launch and asks on the second.
    private static func permission(_ updates: InkpluckUpdates) async throws {
        let firstLaunch = !defaults.bool(forKey: "SUHasLaunchedBefore")
        updates.start()
        if firstLaunch {
            try await wait("Sparkle's first update cycle") { defaults.bool(forKey: "SUHasLaunchedBefore") }
            try await Task.sleep(for: .seconds(3))
            guard findButton("Check Automatically") == nil, !updates.automaticChecks,
                  defaults.object(forKey: "SUEnableAutomaticChecks") == nil,
                  !updates.trialUpdater.sessionInProgress else {
                throw Failure("The first launch asked about or scheduled update checks: " + windowDescriptions())
            }
            try log("First launch: no permission prompt and no scheduled check")
            try log("PASS")
            NSApp.terminate(nil)
            return
        }
        observeWindows(until: "Sparkle's permission prompt") {
            guard let accept = findButton("Check Automatically"), findButton("Don\u{2019}t Check") != nil else { return false }
            guard windowDescriptions().contains("Check for updates automatically?") else {
                throw Failure("Unexpected permission prompt: " + windowDescriptions())
            }
            guard findButton("Automatically download and install updates") == nil else {
                throw Failure("The permission prompt offers automatic installation")
            }
            try log("Second launch asked: Check for updates automatically?")
            accept.performClick(nil)
            perform { try await findAfterPermission(updates) }
            return true
        }
    }

    private static func findAfterPermission(_ updates: InkpluckUpdates) async throws {
        try await wait("automatic checks turned on") { updates.automaticChecks }
        try log("Check Automatically turned on automatic checks")
        try await wait("the update found after Check Automatically") { updates.availableUpdate != nil }
        guard updates.availableUpdate == "0.8.18" else { throw Failure("Found the wrong version") }
        // Sparkle's window may open only while Inkpluck is in front, within 3 s of the user's answer.
        let window = updateWindowVisible
        guard !window || NSApp.isActive else {
            throw Failure("An update window opened while Inkpluck was in the background")
        }
        try log(window ? "The check right after Check Automatically opened Sparkle's window with Inkpluck in front"
                       : "The check right after Check Automatically showed only the arrow for 0.8.18")
        try log("PASS")
        NSApp.terminate(nil)
    }

    private static func failure(_ updates: InkpluckUpdates) async throws {
        let invalidFeed = mode == "invalid-feed"
        updates.start()
        try await wait("manual menu enabled") { updates.canCheck }
        observeWindows(until: "retry after feed outage") {
            guard let retry = findButton("Try Again"), findButton("Cancel") != nil,
                  windowDescriptions().localizedCaseInsensitiveContains("check for updates") else { return false }
            if invalidFeed, !windowDescriptions().localizedCaseInsensitiveContains("signed") {
                throw Failure("Expected a feed signature error: " + windowDescriptions())
            }
            try log("Retrying after " + (invalidFeed ? "feed signature failure" : "feed outage"))
            retry.performClick(nil)
            return true
        }
        expectCurrentVersion(updates)
        updates.check()
    }

    private static func diskImage(_ updates: InkpluckUpdates) async throws {
        updates.start()
        try await wait("manual menu enabled on a disk image") { updates.canCheck }
        observeWindows(until: "instructions to move Inkpluck to Applications") {
            guard let close = findButton("Cancel Update") else { return false }
            guard findButton("Try Again") == nil, windowDescriptions().contains("Applications folder") else {
                throw Failure("Missing disk image recovery instructions: " + windowDescriptions())
            }
            try log("Read-only DMG explained how to install in Applications")
            close.performClick(nil)
            try log("PASS")
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return true
        }
        updates.check()
    }

    private static func checksOff(_ updates: InkpluckUpdates) async throws {
        schedulingProbe = updates.trialUpdater.observe(\.sessionInProgress, options: [.new]) { updater, _ in
            MainActor.assumeIsolated {
                guard updater.sessionInProgress, !updater.canCheckForUpdates else { return }
                schedulingProbe = nil
                updates.setAutomaticChecks(false)
            }
        }
        updates.start()
        try await wait("automatic checks disabled during scheduling") {
            schedulingProbe == nil && !updates.automaticChecks && !updates.trialUpdater.sessionInProgress
        }
        try log("Manual check after turning off automatic checks during scheduling")
        expectCurrentVersion(updates)
        updates.check()
    }

    /// Sparkle's window for an update, once its Markdown release notes are drawn as text.
    private static func offerShown(version: String) throws -> Bool {
        let notes = visibleViews.compactMap { ($0 as? NSTextView)?.string }.joined(separator: "\n")
        guard notes.contains(version + " trial notes") else { return false }
        guard notes.contains("Reads the local test feed"), !notes.contains("*") else {
            throw Failure("The release notes were not drawn from Markdown: " + notes)
        }
        let labels = visibleViews.compactMap { ($0 as? NSTextField)?.stringValue }
        guard labels.contains(where: { $0.contains(version + " is now available") }) else {
            throw Failure("The update window names another version: " + windowDescriptions())
        }
        return true
    }

    /// The edit made here, after Install Update and before Install and Relaunch, must survive the relaunch.
    private static func relaunchWhenReady(_ model: PanelModel) {
        observeWindows(until: "Ready to Install") {
            guard let relaunch = findButton("Install and Relaunch") else { return false }
            guard windowDescriptions().contains("Ready to Install") else {
                throw Failure("Install and Relaunch outside Ready to Install: " + windowDescriptions())
            }
            if testsOrdinaryQuit {
                try quitWhileReady(model)
                return true
            }
            try finalizeEdit(model)
            // The app can quit inside the click.
            try log("Install and Relaunch")
            relaunch.performClick(nil)
            return true
        }
    }

    /// Called only by the trial hook at the entrance to Sparkle's genuine Ready callback.
    static func deferReadyForQuit() -> Bool {
        guard let action = beforeReady else { return false }
        beforeReady = nil
        do { try action() } catch { fail(error) }
        return true
    }

    /// Give Quit a real edit to checkpoint. An older value on disk means that a test cannot pass
    /// just because normal editor autosave happened before the user requested Quit.
    private static func quitWhileReady(_ model: PanelModel) throws {
        guard let id = model.activeHistoryID else { throw Failure("Missing the open history image") }
        try finalizeEdit(model)
        let store = HistoryStore(directory: historyFolder)
        guard try store.saveSelection(SavedSelection(nativeText: "Older saved draft"), for: id) != nil else {
            throw Failure("Could not stage an older draft in the trial history")
        }
        if mode == "quit-ready-save-failure" {
            let draft = historyFolder.appending(path: "entry-\(id.uuidString)/selection.json")
            let previous = draft.deletingLastPathComponent().appending(path: "saved-trial-draft")
            try FileManager.default.moveItem(at: draft, to: previous)
            try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: false)
            observeWindows(until: "the save failure to veto Quit") {
                guard let ok = findButton("OK"), windowDescriptions().contains("Couldn’t save your edit") else { return false }
                ok.performClick(nil)
                perform {
                    let info = Bundle.main.bundleURL.appending(path: "Contents/Info.plist")
                    let disk = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any]
                    guard disk?["CFBundleVersion"] as? String == "17", model.selectionText == edited else {
                        throw Failure("A failed checkpoint installed the update or discarded the edit")
                    }
                    model.editCopyPreview("Still editable after Quit")
                    model.copy(all: false)
                    guard board.string(forType: .string) == "Still editable after Quit" else {
                        throw Failure("Could not edit and copy after the quit veto")
                    }
                    try log("The save failure kept build 17 running, with its edit still copyable")
                    try FileManager.default.removeItem(at: draft)
                    try FileManager.default.moveItem(at: previous, to: draft)
                    try finalizeEdit(model)
                    _ = try store.saveSelection(SavedSelection(nativeText: "Older saved draft"), for: id)
                    try requestOrdinaryQuit(final: true)
                }
                return true
            }
            try requestOrdinaryQuit(final: false)
        } else {
            try requestOrdinaryQuit(final: true)
        }
    }

    private static func requestOrdinaryQuit(final: Bool) throws {
        try log(final ? "Ordinary Quit with prepared installer" : "Attempting Quit with an unsavable edit")
        // Let the Ready window observer return, then quit from the main queue like the menu action.
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private static func finalizeEdit(_ model: PanelModel) throws {
        model.editCopyPreview(edited)
        guard model.selectionText == edited else { throw Failure("Last-minute edit was lost") }
        defaults.set(model.previewParts, forKey: "TrialEditedParts")
        try log("Edited the preview to " + String(reflecting: edited))
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.isHidden ? [] : [view] + view.subviews.flatMap(descendants)
    }

    private static var visibleViews: [NSView] {
        NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(descendants)
    }

    private static func findButton(_ title: String) -> NSButton? {
        visibleViews.compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled }
    }

    /// Sparkle ignores a check while a session, including its scheduling probe, is running or still ending. A person can't
    /// click again that soon after closing Sparkle's window, but the trial can.
    private static func sessionEnded(_ updates: InkpluckUpdates) -> Bool {
        !updates.trialUpdater.sessionInProgress && updates.trialUpdater.canCheckForUpdates
    }

    /// Sparkle's update window, whose hidden title stays "Software Update".
    private static var updateWindowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.title == "Software Update" } || findButton("Install Update") != nil
    }

    private static func expectCurrentVersion(_ updates: InkpluckUpdates) {
        var confirmation: (message: String, close: NSButton)?
        let inspect: @MainActor (NSWindow) -> Void = { window in
            guard confirmation == nil, let content = window.contentView else { return }
            let views = descendants(content)
            let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
            let buttons = views.compactMap { $0 as? NSButton }
            guard texts.contains(where: { $0.localizedCaseInsensitiveContains("up to date") }),
                  let close = buttons.first(where: { $0.title == "OK" && $0.isEnabled }),
                  buttons.contains(where: { $0.title == "Version History" && $0.isEnabled }) else { return }
            confirmation = (texts.joined(separator: " | "), close)
        }
        // A keyboard equivalent can close a real modal between two timer ticks on a live Mac.
        // Capture the alert's own text and buttons as soon as AppKit presents or draws it.
        let observers = [NSWindow.didBecomeKeyNotification, NSWindow.didUpdateNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated { inspect(window) }
            }
        }
        observeWindows(until: "current-version feedback") {
            NSApp.windows.filter(\.isVisible).forEach(inspect)
            guard let confirmation else { return false }
            observers.forEach(NotificationCenter.default.removeObserver)
            guard updates.availableUpdate == nil else { throw Failure("A stale update is still offered") }
            try log("Manual feedback: " + confirmation.message)
            if confirmation.close.window?.isVisible == true { confirmation.close.performClick(nil) }
            try log("PASS")
            // Sparkle may be returning from an AppKit modal loop.
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return true
        }
    }

    private static func windowDescriptions() -> String {
        let windows = NSApp.windows.filter(\.isVisible).map(\.title)
        let buttons = visibleViews.compactMap { ($0 as? NSButton)?.title }
        let labels = visibleViews.compactMap { ($0 as? NSTextField)?.stringValue }
        let texts = visibleViews.compactMap { ($0 as? NSTextView)?.string }
        return (windows + buttons + labels + texts).filter { !$0.isEmpty }.joined(separator: " | ")
    }

    private static func fail(_ error: Error) {
        try? log("FAIL " + error.localizedDescription)
        NSApp.terminate(nil)
    }

    /// Runs a later step on the main actor and reports its failure like any other.
    private static func perform(_ step: @escaping @Sendable @MainActor () async throws -> Void) {
        Task { @MainActor in
            do {
                try await step()
            } catch {
                fail(error)
            }
        }
    }

    // A main-actor Task alone can be suspended by the same AppKit alert it needs to dismiss.
    private static func observeWindows(until description: String, action: @escaping @MainActor () throws -> Bool) {
        let deadline = ContinuousClock.now + .seconds(35)
        let timer = Timer(timeInterval: 0.1, repeats: true) { timer in
            let finished = MainActor.assumeIsolated {
                do {
                    guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for " + description + ". Windows: " + windowDescriptions()) }
                    return try action()
                } catch {
                    fail(error)
                    return true
                }
            }
            if finished { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func prepareHistory(_ model: PanelModel) async throws {
        try await wait("private history") { model.historySettingsReady }
        guard model.historyEntries.isEmpty,
              let icon = NSApplication.shared.applicationIconImage.tiffRepresentation,
              let png = Data(base64Encoded: trialFixture) else { throw Failure("Invalid fresh trial") }
        for (bytes, type, count) in [(png, NSPasteboard.PasteboardType.png, 1), (icon, .tiff, 2)] {
            board.clearContents()
            guard board.setData(bytes, forType: type) else { throw Failure("Could not write private fixture image.") }
            model.opened()
            try await wait("captured history image \(count)") { model.historyEntries.count == count }
            guard let id = model.historyEntries.first?.id else { throw Failure("Missing captured image.") }
            model.selectHistory(id)
            try await wait("opened history image \(count)") { model.activeHistoryID == id }
        }
        guard let olderImage = model.historyEntries.last?.id else { throw Failure("Missing older image") }
        model.selectHistory(olderImage)
        // The first trial on a Mac also waits while macOS prepares the document reader for this bundle ID, which takes
        // most of a minute and longer on a busy Mac. Live Text alone gives no geometry. Later trials reuse the preparation.
        try await wait("older active image and its OCR geometry", seconds: 360) {
            model.activeHistoryID == olderImage && model.result?.fragmentMap != nil
        }
        guard let map = model.result?.fragmentMap,
              let airway = map.word(at: CGPoint(x: 230, y: 269)), airway.text == "AIRWAY",
              let keypad = map.word(at: CGPoint(x: 110, y: 69)), keypad.text == "KEYPAD",
              let way = map.span(in: (airway.range.upperBound - 3)..<airway.range.upperBound),
              let key = map.span(in: keypad.range.lowerBound..<(keypad.range.lowerBound + 3)) else {
            throw Failure("OCR fixture geometry mismatch")
        }
        model.commitFragment(way, additive: false)
        model.commitFragment(key, additive: true)
        guard model.selectionText == "WAYKEY" else { throw Failure("Selection order is wrong") }
        model.copy(all: false)
        guard board.string(forType: .string) == "WAYKEY" else { throw Failure("Original copy differs") }
        defaults.set(model.historyEntries.map { $0.id.uuidString }, forKey: "TrialHistoryIDs")
        defaults.set(model.fragments.map { $0.id.uuidString }, forKey: "TrialFragmentIDs")
        defaults.set(try JSONEncoder().encode([way, key]), forKey: "TrialSpans")
        defaults.set(ProcessInfo.processInfo.processIdentifier, forKey: "TrialOldPID")
        defaults.set(Bundle.main.bundleURL.resolvingSymlinksInPath().path, forKey: "TrialInstallPath")
        try log("Saved two images and copied ordered WAY and KEY selections as WAYKEY")
    }

    private static func verifyHistory(_ model: PanelModel) async throws {
        try await wait("history") { model.historySettingsReady }
        if let edited = defaults.stringArray(forKey: "TrialHistoryIDs")?.last.flatMap(UUID.init) { model.selectHistory(edited) }
        try await wait("the edited image") { model.result?.fragmentMap != nil }
        guard defaults.integer(forKey: "TrialOldPID") != ProcessInfo.processInfo.processIdentifier,
              defaults.string(forKey: "TrialInstallPath") == Bundle.main.bundleURL.resolvingSymlinksInPath().path,
              let ids = defaults.stringArray(forKey: "TrialHistoryIDs"), ids.count == 2,
              model.historyEntries.map({ $0.id.uuidString }) == ids,
              model.activeHistoryID?.uuidString == ids.last,
              model.fragments.map({ $0.id.uuidString }) == defaults.stringArray(forKey: "TrialFragmentIDs"),
              let data = defaults.data(forKey: "TrialSpans"),
              model.fragments.map(\.span) == (try JSONDecoder().decode([FragmentSpan].self, from: data)),
              model.previewParts == defaults.stringArray(forKey: "TrialEditedParts"),
              model.selectionText == edited else { throw Failure("Relaunched history or edited selection differs") }
        let previousVersion = board.changeCount
        model.copy(all: false)
        if edited.isEmpty {
            guard !model.canCopySelection, board.changeCount == previousVersion else {
                throw Failure("An intentionally empty preview was copied")
            }
        } else {
            guard model.canCopySelection, board.string(forType: .string) == edited else {
                throw Failure("Restored copy differs")
            }
        }
        try log("Restored ordered image IDs, both fragment IDs/ranges, edited parts and clipboard behavior")
    }
}
