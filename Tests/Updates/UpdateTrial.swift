import AppKit
import Sparkle

/// Compiled only into the two disposable smoke-test bundles, never into Inkpluck.
@MainActor
enum UpdateTrial {
    static let defaults = UserDefaults.standard
    static let directory = URL.applicationSupportDirectory.appending(path: "SparkleTrial", directoryHint: .isDirectory)
    static let board = NSPasteboard.withUniqueName()
    private static var schedulingProbe: NSKeyValueObservation?
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    static var edited: String { trial.hasPrefix("automatic-") ? "" : "WAY · Key" }

    static func makeModel() -> PanelModel {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--trial"), args.indices.contains(i + 1), version == "17" {
            defaults.set(args[i + 1], forKey: "InkpluckTrial")
        }
        return PanelModel(pasteboard: board, historyStore: HistoryStore(directory: historyFolder))
    }

    static var trial: String { defaults.string(forKey: "InkpluckTrial") ?? "missing" }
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

    static func wait(_ label: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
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
                let withdrawn = trial.hasPrefix("withdrawn-")
                let tampered = trial.hasPrefix("tampered-")
                let replacement = trial.hasPrefix("replacement-")
                let checksOff = trial.hasPrefix("checks-off-")
                let diskImage = trial.hasPrefix("disk-image-")
                let automatic = trial.hasPrefix("automatic-") || withdrawn || tampered || replacement || checksOff
                let invalidFeed = trial.hasPrefix("invalid-feed-")
                let failure = trial.hasPrefix("failure-") || invalidFeed
                if !failure && !diskImage && !checksOff { try await prepareHistory(model) }
                defaults.set(automatic, forKey: "SUEnableAutomaticChecks")
                defaults.set(true, forKey: "SUHasLaunchedBefore")
                defaults.set(Date.distantPast, forKey: "SULastCheckTime")
                defaults.set("http://127.0.0.1:1/obsolete.xml", forKey: "SUFeedURL")
                if trial.hasPrefix("automatic-") {
                    try finalizeEdit(model)
                    installDuringSchedulingProbe(updates)
                    updates.start()
                    return
                }
                if checksOff {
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
                    return
                }
                updates.start()
                if diskImage {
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
                } else if failure {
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
                } else if automatic {
                    // Wait for Sparkle's scheduler, then install the build shown by the arrow.
                    try await wait("scheduled update indicator") { updates.availableUpdate != nil }
                    guard let offer = updates.availableUpdate, offer.displayVersion == "0.8.18",
                          findButton("Install and Relaunch") == nil else {
                        throw Failure("Automatic check interrupted the editor or offered the wrong version")
                    }
                    try log("Scheduled check offered 0.8.18 without a modal prompt")
                    if withdrawn {
                        expectCurrentVersion(updates, withdrawnBuild: offer.build)
                    } else if replacement {
                        observeWindows(until: "new consent for a replacement release") {
                            guard let later = findButton("Later"), findButton("Install and Relaunch") != nil else { return false }
                            guard windowDescriptions().contains("0.8.19"), updates.availableUpdate?.build == "19" else {
                                throw Failure("The new confirmation did not identify the replacement")
                            }
                            later.performClick(nil)
                            try log("Declined replacement build 19 after choosing build 18")
                            try log("PASS")
                            DispatchQueue.main.async { NSApp.terminate(nil) }
                            return true
                        }
                    } else {
                        try finalizeEdit(model)
                        if tampered {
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
                    }
                    updates.installOfferedUpdate(build: offer.build)
                } else {
                    try await wait("manual menu enabled") { updates.canCheck }
                    var deferredOnce = false
                    observeWindows(until: "manual update offer") {
                        guard let install = findButton("Install and Relaunch") else { return false }
                        guard updates.availableUpdate?.displayVersion == "0.8.18" else { throw Failure("Unexpected offered version") }
                        if !deferredOnce {
                            guard let later = findButton("Later") else { throw Failure("Missing Later button") }
                            deferredOnce = true
                            later.performClick(nil)
                            Task { @MainActor in
                                do {
                                    try await wait("manual check after Later") { updates.canCheck }
                                    updates.check()
                                } catch {
                                    try? log("FAIL " + error.localizedDescription)
                                    NSApp.terminate(nil)
                                }
                            }
                            return false
                        }
                        try finalizeEdit(model)
                        install.performClick(nil)
                        return true
                    }
                    try log("Manual Check for Updates")
                    updates.check()
                }
            } else if version == "18" {
                guard updates.didJustUpdate else { throw Failure("Missing successful update confirmation") }
                try await verifyHistory(model)
                defaults.set(false, forKey: "SUEnableAutomaticChecks")
                updates.start()
                try await wait("manual menu enabled after relaunch") { updates.canCheck }
                expectCurrentVersion(updates)
                updates.check()
            } else { throw Failure("Unexpected trial build") }
        } catch {
            try? log("FAIL " + error.localizedDescription)
            NSApp.terminate(nil)
        }
    }

    private static func installDuringSchedulingProbe(_ updates: InkpluckUpdates) {
        // After discovering an update, Sparkle briefly probes the installer to schedule its next
        // check. Observe the synchronous transition so this test catches a click inside the probe.
        schedulingProbe = updates.trialUpdater.observe(\.sessionInProgress, options: [.new]) { updater, _ in
            MainActor.assumeIsolated {
                guard updater.sessionInProgress, !updater.canCheckForUpdates,
                      let offer = updates.availableUpdate, offer.displayVersion == "0.8.18" else { return }
                schedulingProbe = nil
                do {
                    guard findButton("Install and Relaunch") == nil else { throw Failure("Scheduled check opened a dialog") }
                    try log("Clicking Install and Relaunch during the scheduling probe")
                    updates.installOfferedUpdate(build: offer.build)
                } catch {
                    try? log("FAIL " + error.localizedDescription)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private static func finalizeEdit(_ model: PanelModel) throws {
        model.editCopyPreview(edited)
        guard model.selectionText == edited else { throw Failure("Last-minute edit was lost") }
        defaults.set(model.previewParts, forKey: "TrialEditedParts")
        try log("Install and Relaunch immediately after editing the preview to " + String(reflecting: edited))
    }

    private static var visibleViews: [NSView] {
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        return NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(descendants)
    }

    private static func findButton(_ title: String) -> NSButton? {
        visibleViews.compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled }
    }

    private static func expectCurrentVersion(_ updates: InkpluckUpdates, withdrawnBuild: String? = nil) {
        var pendingClick = withdrawnBuild
        observeWindows(until: "current-version feedback") {
            guard let close = findButton("OK") else { return false }
            let labels = visibleViews.compactMap { ($0 as? NSTextField)?.stringValue }
            guard labels.contains(where: { $0.localizedCaseInsensitiveContains("up to date") }) else { return false }
            guard updates.availableUpdate == nil else { throw Failure("A stale update is still offered") }
            if let build = pendingClick {
                pendingClick = nil
                // Submit a popover's saved build while Sparkle is still displaying another check's result.
                updates.installOfferedUpdate(build: build)
                try log("Queued a withdrawn offer during the current-version dialog")
                close.performClick(nil)
                return false
            }
            try log("Manual feedback: " + labels.filter { !$0.isEmpty }.joined(separator: " | "))
            close.performClick(nil)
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
        return (windows + buttons + labels).filter { !$0.isEmpty }.joined(separator: " | ")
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
                    try? log("FAIL " + error.localizedDescription)
                    NSApp.terminate(nil)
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
        try await wait("older active image and its OCR geometry") {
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
        try await wait("restored editor") { model.historySettingsReady && model.result?.fragmentMap != nil }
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
        try log("Restored ordered image IDs, active image, both fragment IDs/ranges, edited parts and clipboard behavior")
    }
}
