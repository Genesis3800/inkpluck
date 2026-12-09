import AppKit
import UniformTypeIdentifiers

/// Compiled only into the two disposable smoke-test bundles, never into Inkpluck.
@MainActor
enum UpdateTrial {
    static let defaults = UserDefaults.standard
    static let directory = URL.applicationSupportDirectory.appending(path: "SparkleTrial", directoryHint: .isDirectory)
    static let board = NSPasteboard.withUniqueName()
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    static let edited = "WAY · Key"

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

    static func run(_ model: PanelModel, _ updates: (any UpdateChecking)?) async {
        do {
            guard let updates else { throw Failure("Updates are unconfigured") }
            try log("Opened build \(version ?? "?") PID \(ProcessInfo.processInfo.processIdentifier)")
            model.opened()
            if version == "17" {
                if trial.hasPrefix("unavailable-") {
                    defaults.set(false, forKey: "SUEnableAutomaticChecks")
                    try await checkAlert(updates, expecting: ["error", "update feed", "couldn’t", "could not"])
                    try log("PASS")
                    NSApp.terminate(nil)
                    return
                }
                try await prepareHistory(model)
                let automatic = trial.hasPrefix("automatic-")
                defaults.set(automatic, forKey: "SUEnableAutomaticChecks")
                defaults.set(true, forKey: "SUHasLaunchedBefore")
                defaults.set(Date.distantPast, forKey: "SULastCheckTime")
                updates.start()
                if automatic {
                    // Wait for Sparkle's actual scheduler. Do not request a manual/background check here.
                    try await wait("scheduled update indicator") { updates.updateAvailable && updates.canCheck }
                    try log("Scheduled check offered build 18 before any manual request")
                } else {
                    try await wait("manual menu enabled") { updates.canCheck }
                    try log("Manual Check for Updates")
                }
                updates.check() // Same action as the menu or the scheduled-update arrow.
                try await acceptUpdate()
            } else if version == "18" {
                try await verifyHistory(model)
                if trial.hasPrefix("manual-") {
                    try await checkAlert(updates, expecting: ["up to date", "latest version", "newest version"])
                }
                try log("PASS")
                NSApp.terminate(nil)
            } else { throw Failure("Unexpected trial build") }
        } catch {
            try? log("FAIL " + error.localizedDescription)
            NSApp.terminate(nil)
        }
    }

    private static func prepareHistory(_ model: PanelModel) async throws {
        try await wait("private history") { model.historySettingsReady }
        guard model.historyEntries.isEmpty,
              let icon = NSApplication.shared.applicationIconImage.tiffRepresentation,
              let png = Data(base64Encoded: trialFixture) else { throw Failure("Invalid fresh trial") }
        for (bytes, type, count) in [(icon, UTType.tiff, 1), (png, UTType.png, 2)] {
            model.paste([NSItemProvider(item: bytes as NSData, typeIdentifier: type.identifier)])
            try await wait("pasted history image \(count)") {
                model.historyEntries.count == count && model.activeHistoryID == model.historyEntries.first?.id
            }
        }
        try await wait("OCR geometry") { model.result?.fragmentMap != nil }
        guard let map = model.result?.fragmentMap,
              let airway = map.word(at: CGPoint(x: 230, y: 269)), airway.text == "AIRWAY",
              let keypad = map.word(at: CGPoint(x: 110, y: 69)), keypad.text == "KEYPAD",
              let way = map.span(in: (airway.range.upperBound - 3)..<airway.range.upperBound),
              let key = map.span(in: keypad.range.lowerBound..<(keypad.range.lowerBound + 3)) else {
            throw Failure("OCR fixture geometry mismatch")
        }
        model.commitFragment(way, additive: false)
        model.commitFragment(key, additive: true)
        model.editCopyPreview(edited)
        guard model.selectionText == edited else { throw Failure("Edit failed") }
        defaults.set(model.historyEntries.map { $0.id.uuidString }, forKey: "TrialHistoryIDs")
        defaults.set(model.fragments.map { $0.id.uuidString }, forKey: "TrialFragmentIDs")
        defaults.set(try JSONEncoder().encode([way, key]), forKey: "TrialSpans")
        defaults.set(ProcessInfo.processInfo.processIdentifier, forKey: "TrialOldPID")
        try log("Saved two images, two ordered fragments, and edited Copy Preview")
    }

    private static func verifyHistory(_ model: PanelModel) async throws {
        try await wait("restored editor") { model.historySettingsReady && model.result?.fragmentMap != nil }
        guard defaults.integer(forKey: "TrialOldPID") != ProcessInfo.processInfo.processIdentifier,
              let ids = defaults.stringArray(forKey: "TrialHistoryIDs"), ids.count == 2,
              model.historyEntries.map({ $0.id.uuidString }) == ids,
              model.activeHistoryID?.uuidString == ids.first,
              model.fragments.map({ $0.id.uuidString }) == defaults.stringArray(forKey: "TrialFragmentIDs"),
              let data = defaults.data(forKey: "TrialSpans"),
              model.fragments.map(\.span) == (try JSONDecoder().decode([FragmentSpan].self, from: data)),
              model.selectionText == edited else { throw Failure("Relaunched history or edited selection differs") }
        model.copy(all: false)
        guard board.string(forType: .string) == edited else { throw Failure("Restored copy differs") }
        try log("Restored both IDs in order, active image, original ranges, edited text and exact clipboard output")
    }

    private static func buttons(in view: NSView) -> [NSButton] {
        ([view as? NSButton].compactMap { $0 }) + view.subviews.flatMap(buttons(in:))
    }

    private static func alertText(in view: NSView) -> String {
        ([((view as? NSTextField)?.stringValue ?? "")] + view.subviews.map(alertText(in:))).joined(separator: " ")
    }

    private static func checkAlert(_ updates: any UpdateChecking, expecting words: [String]) async throws {
        updates.start()
        try await wait("manual check") { updates.canCheck }
        var message: String?
        let poll = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, let content = window.contentView else { return }
                message = alertText(in: content).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                NSApp.stopModal()
            }
        }
        RunLoop.main.add(poll, forMode: .modalPanel)
        defer { poll.invalidate() }
        updates.check()
        try await wait("update result dialog") { message != nil }
        guard let message, words.contains(where: { message.lowercased().contains($0) }) else {
            throw Failure("Unexpected update dialog: " + (message ?? "(empty)"))
        }
        try log("Manual check displayed: " + message)
    }

    private static func acceptUpdate() async throws {
        let deadline = ContinuousClock.now + .seconds(90)
        var lastDescription = ""
        while ContinuousClock.now < deadline {
            let windows = NSApp.windows.filter(\.isVisible)
            let controls = windows.compactMap(\.contentView).flatMap(buttons(in:)).filter { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
            let description = (windows.map(\.title) + controls.map(\.title)).joined(separator: " | ")
            if description != lastDescription { try log(description); lastDescription = description }
            if let button = controls.first(where: { ["Install Update", "Install and Relaunch", "Install and Restart"].contains($0.title) }) {
                try log("Pressed " + button.title)
                button.performClick(nil)
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure("Sparkle did not install and relaunch")
    }
}
