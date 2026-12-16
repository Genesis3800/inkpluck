import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
enum PreferenceChecks {
    static func run(directory: URL) async throws {
        try checkSavedChoices()
        try checkShortcutRules()
        try await checkRecorder()
        try await checkExcludedApps(directory: directory)
        try await checkTypedLimit()
        try await checkStorage(directory: directory.appending(path: "storage"))
    }

    private static func checkSavedChoices() throws {
        let defaults = try MemoryDefaults.make()
        let first = Preferences(defaults: defaults)
        try check(first.shortcut == .standard && first.textLimit == 200 && first.excludedApps == Preferences.usualExcludedApps,
                  "A new user gets ⇧⌘C, 200 texts and the usual password apps left out")
        first.shortcut = nil
        first.excludedApps = []
        first.opensPaneOnHover = false
        let relaunched = Preferences(defaults: defaults)
        try check(relaunched.shortcut == nil && relaunched.excludedApps.isEmpty && !relaunched.opensPaneOnHover,
                  "A removed shortcut, an emptied app list and a switch turned off stay that way after a relaunch")
        relaunched.shortcut = Shortcut(keyCode: UInt16(kVK_F5), modifiers: 0)
        defaults.set(5000, forKey: "textLimit")
        let again = Preferences(defaults: defaults)
        try check(again.shortcut?.displayName == "F5" && again.textLimit == 1000,
                  "A new shortcut is saved, and a saved limit stays in range")
    }

    private static func checkShortcutRules() throws {
        func shortcut(_ key: Int, _ modifiers: NSEvent.ModifierFlags = []) -> Shortcut {
            Shortcut(keyCode: UInt16(key), modifiers: modifiers.rawValue)
        }
        func isRefused(_ shortcut: Shortcut) -> Bool { if case .refused = shortcut.entry { true } else { false } }

        try check(Shortcut.standard.displayName == "⇧⌘C" && Shortcut.standard.spokenName == "Shift Command C" &&
                  shortcut(kVK_Space, [.command, .shift, .option, .control]).displayName == "⌃⌥⇧⌘Space",
                  "Shortcuts are named as menus name them, and in words for VoiceOver")
        let accepted = [.standard, shortcut(kVK_ANSI_V, [.command, .shift]), shortcut(kVK_Space, .option),
                        shortcut(kVK_ANSI_K, .control), shortcut(kVK_F5), shortcut(kVK_F5, .shift),
                        shortcut(kVK_LeftArrow, [.control, .option])]
        try check(accepted.allSatisfy { $0.entry == .accepted },
                  "Keys with Command, Option or Control can be shortcuts, and function keys alone")
        let refused = [shortcut(kVK_ANSI_C), shortcut(kVK_ANSI_C, .shift), shortcut(kVK_Space), shortcut(kVK_Return),
                       shortcut(kVK_ANSI_C, .command), shortcut(kVK_ANSI_V, .command), shortcut(kVK_ANSI_Q, .command),
                       shortcut(kVK_ANSI_Z, [.command, .shift]), shortcut(kVK_LeftArrow, .option), shortcut(kVK_Delete, .command),
                       shortcut(kVK_RightArrow, [.command, .shift])]
        try check(refused.allSatisfy(isRefused), "Keys that type or edit text, and the commands every app has, are refused")
        try check(shortcut(kVK_Escape).entry == .cancellation && shortcut(kVK_Delete).entry == .removal,
                  "Escape cancels and Delete removes the shortcut")

        // The same keys have other letters on other keyboards. Looking a layout up doesn't choose it.
        func layout(_ name: String) throws -> TISInputSource {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout." + name] as CFDictionary
            let found = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            guard let source = found?.first else {
                throw CheckFailure("This Mac has no \(name) keyboard layout.")
            }
            return source
        }
        try check(Shortcut.keyName(UInt16(kVK_ANSI_Q), in: try layout("French")) == "A" &&
                  Shortcut.keyName(UInt16(kVK_ANSI_Y), in: try layout("German")) == "Z" &&
                  Shortcut.keyName(UInt16(kVK_ANSI_C), in: try layout("US")) == "C",
                  "A key is named as its keyboard layout names it")
    }

    private static func checkRecorder() async throws {
        let preferences = Preferences(defaults: try MemoryDefaults.make())
        let events = EventList()
        let window = PanelWindow(RecorderHost(preferences: preferences) { events.add($0 ? "starts" : "ends") }, width: 392)
        defer { window.close() }
        func press(_ key: Int, _ modifiers: NSEvent.ModifierFlags = []) throws {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.panel.windowNumber,
                                         context: nil, characters: "x", charactersIgnoringModifiers: "x",
                                         isARepeat: false, keyCode: UInt16(key))
            guard let event else { throw CheckFailure("No key event.") }
            if !window.panel.performKeyEquivalent(with: event) { window.panel.sendEvent(event) }
        }
        func shows(_ text: String) async throws {
            try await waitUntil("the shortcut button showing \(text)", timeout: .seconds(4)) {
                window.host.layoutSubtreeIfNeeded()
                let value: String? = accessibilityButton("recordShortcut", in: window.host)?.accessibilityValue?()
                return value == text
            }
        }
        func record() async throws {
            try await pressButton("recordShortcut", in: window.host)
            try await shows("Type a shortcut")
            try await waitUntil("the keyboard going to the button") { window.panel.firstResponder !== window.panel }
        }

        try await shows("Shift Command C")
        try press(kVK_ANSI_K, [.control, .option])
        try check(preferences.shortcut == .standard, "Keys change nothing until the button is clicked")
        try await record()
        try press(kVK_ANSI_C, .command)
        try await shows("Type a shortcut")
        try await waitUntil("the reason", timeout: .seconds(4)) {
            texts(in: window.host).contains("Other apps need ⌘C. Try another one.")
        }
        try check(preferences.shortcut == .standard, "⌘C is refused with a reason, and the button waits for another key")
        try press(kVK_ANSI_K, [.control, .option])
        try await shows("Control Option K")
        try check(preferences.shortcut?.displayName == "⌃⌥K" && !texts(in: window.host).contains { $0.hasPrefix("Other apps") },
                  "The next key is saved and shown, and the reason goes away")
        try await record()
        try press(kVK_Escape)
        try await shows("Control Option K")
        try await record()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window.panel)
        try await shows("Control Option K")
        try await record()
        try press(kVK_Delete)
        try await shows("None")
        try check(preferences.shortcut == nil, "Escape and leaving the window keep the shortcut, and Delete removes it")
        try await record()
        preferences.excludedApps = []  // Takes the recorder out of the window, as choosing another pane does.
        try await waitUntil("the recorder going away") { accessibilityButton("recordShortcut", in: window.host) == nil }
        try check(events.all == Array(repeating: ["starts", "ends"], count: 5).flatMap(\.self),
                  "Inkpluck's own shortcut rests exactly while a new one is typed")
    }

    private static func checkExcludedApps(directory: URL) async throws {
        let finderName = FileManager.default.displayName(atPath: "/System/Applications/Passwords.app").replacing(".app", with: "")
        try check(ExcludedApp("com.apple.Passwords").name == finderName &&
                  ExcludedApp("com.example.1password").name == "1Password",
                  "Apps go by their name in Finder, or by the end of their identifier when they aren't installed")
        let app = directory.appending(path: "Ledger.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "app.ledger.desk", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Info.plist"))
        let preferences = Preferences(defaults: try MemoryDefaults.make())
        preferences.exclude([app.deletingLastPathComponent(), app.deletingLastPathComponent()])
        try check(preferences.excludedApps == Preferences.usualExcludedApps + ["app.ledger.desk"],
                  "A chosen app joins the list once")

        let window = PanelWindow(PrivacySettingsView(preferences: preferences), width: 392)
        defer { window.close() }
        func remove(_ name: String) async throws {
            func find() -> AnyObject? { elements(in: window.host).first { $0.accessibilityLabel?() == "Remove \(name)" } }
            try await waitUntil("Remove \(name)", timeout: .seconds(4)) { find() != nil }
            guard find()?.accessibilityPerformPress?() == true else { throw CheckFailure("Could not remove \(name).") }
            try await waitUntil("\(name) leaving the list", timeout: .seconds(4)) { find() == nil }
        }
        try await remove("Desk")
        try check(preferences.excludedApps == Preferences.usualExcludedApps, "Remove takes one app off the list")
        for id in Preferences.usualExcludedApps { try await remove(ExcludedApp(id).name) }
        try await waitUntil("the empty list's line") {
            texts(in: window.host).contains("No apps. Inkpluck saves copies from all of them.")
        }
        try check(preferences.excludedApps.isEmpty, "An empty list says that every app's copies are saved")
    }

    private static func checkTypedLimit() async throws {
        var chosen: [Int] = []
        let row = LimitRow(title: "Keep pictures", limit: 20, choices: [10, 20, 50, 100], range: HistorySettings.imageLimits,
                           change: { chosen.append($0) }, isTyping: true)
        let window = PanelWindow(row, width: 392)
        defer { window.close() }
        func field() -> NSTextField? { descendant(of: window.host) { $0.isEditable } }
        try await waitUntil("the number field") { field() != nil }
        func enter(_ text: String) throws {
            guard let field = field(), window.panel.makeFirstResponder(field),
                  let editor = window.panel.firstResponder as? NSTextView else {
                throw CheckFailure("The number field can't be typed in.")
            }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertNewline(nil)
        }
        for invalid in ["0", "-1", "1.5", "1e2", "500", "ten", String(repeating: "9", count: 50)] {
            try enter(invalid)
            try await ReadingChecks.settle(0.05)
            guard chosen.isEmpty, field() != nil else { throw CheckFailure("The limit \(invalid) was taken.") }
        }
        try enter(" 35 ")
        try await waitUntil("the menu coming back") { field() == nil }
        try check(chosen == [35], "A typed limit must be a whole number in range, and is then used once")
    }

    private static func checkStorage(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 5)
        let preferences = Preferences(defaults: try MemoryDefaults.make())
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        for number in 1...6 {
            clips.add(.text("Harbour Ferries timetable \(number)"), at: Date(timeIntervalSinceReferenceDate: Double(number)),
                      limit: preferences.textLimit)
        }
        try await waitUntil("six texts and five pictures", timeout: .seconds(5)) {
            clips.isReady && clips.clips.count == 6 && stage.model.historySettingsReady
        }
        guard let oldest = clips.clips.min(by: { $0.date < $1.date }) else { throw CheckFailure("No oldest text.") }
        clips.setPin(0, for: oldest.id)
        let storage = StorageSettings(model: stage.model, preferences: preferences, clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        storage.limitTexts(to: 5)
        try check(preferences.textLimit == 5 && storage.removal == nil && clips.clips.count == 6,
                  "A limit that removes nothing applies at once, and a pinned text doesn't count")
        storage.limitTexts(to: 2)
        try check(storage.removal == .texts(3, newLimit: 2), "A limit that removes texts asks first, with their number")
        try await answer("Cancel", on: window.panel)
        try check(preferences.textLimit == 5 && clips.clips.count == 6, "Cancel keeps the limit and every text")
        storage.limitTexts(to: 2)
        try await answer("Remove 3 Items", on: window.panel)
        try await waitUntil("three texts", timeout: .seconds(4)) { clips.clips.count == 3 }
        let kept = Set([1, 5, 6].map { "Harbour Ferries timetable \($0)" })
        try check(preferences.textLimit == 2 && Set(clips.clips.map(\.title)) == kept,
                  "Confirm keeps the two newest texts and the pinned one")

        await storage.limitPictures(to: 3)
        try check(storage.removal == .pictures(2), "Fewer pictures ask first too")
        try await answer("Remove 2 Pictures", on: window.panel)
        try await waitUntil("three pictures") { !stage.model.isChangingHistory && stage.model.historyEntries.count == 3 }
        try check(stage.model.imageLimit == 3 && stage.model.historyEntries.map(\.id) == stage.ids.suffix(3).reversed(),
                  "Confirm keeps the newest pictures")

        try await pressButton("clearEverything", in: window.host)
        try await waitUntil("the numbers of pictures and texts in the question", timeout: .seconds(4)) {
            guard let question = window.panel.attachedSheet?.contentView else { return false }
            let words: NSTextField? = descendant(of: question) {
                $0.stringValue.hasPrefix("This removes 3 pictures and 3 texts, links and files from Inkpluck, also pinned ones.")
            }
            return words != nil
        }
        try await answer("Cancel", on: window.panel)
        try check(clips.clips.count == 3 && stage.model.historyEntries.count == 3, "Cancelling Clear Everything keeps everything")
        try await pressButton("clearEverything", in: window.host)
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("an empty Inkpluck") {
            !stage.model.isChangingHistory && stage.model.historyEntries.isEmpty && clips.clips.isEmpty
        }
        let left = try await stage.store.snapshot().entries
        try check(left.isEmpty && storage.removal == nil && preferences.textLimit == 2 && stage.model.imageLimit == 3,
                  "Clear Everything asks once, then removes pictures, texts and pins, but no settings")
        clips.add(.text("Studio lease.pdf"), at: .now, limit: 2)
        try await waitUntil("a new text", timeout: .seconds(5)) { clips.clips.count == 1 }
        try await pressButton("clearEverything", in: window.host)
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("an empty Inkpluck again", timeout: .seconds(4)) { clips.clips.isEmpty }
        try check(storage.removal == nil, "Clear Everything also works with only texts")
        await stage.finish()
        await clips.finish()
    }

    /// Clicks a button of the question on a window, and waits until it has gone.
    static func answer(_ button: String, on window: NSWindow) async throws {
        try await waitUntil("the question", timeout: .seconds(4)) { window.attachedSheet != nil }
        guard let question = window.attachedSheet?.contentView,
              let found: NSButton = descendant(of: question, matching: { $0.title == button }) else {
            throw CheckFailure("The question has no \(button) button.")
        }
        found.performClick(nil)
        try await waitUntil("the question going away", timeout: .seconds(4)) { window.attachedSheet !== question.window }
    }

    private static func elements(in parent: AnyObject) -> [AnyObject] {
        [parent] + (parent.accessibilityChildren?() ?? []).flatMap { elements(in: $0 as AnyObject) }
    }

    private static func texts(in host: NSView) -> [String] {
        host.layoutSubtreeIfNeeded()
        return elements(in: host).compactMap { element -> String? in
            let value: String? = element.accessibilityValue?()
            return value
        }
    }
}

/// The shortcut's setting, which goes away once no app is excluded.
private struct RecorderHost: View {
    @Bindable var preferences: Preferences
    let recording: (Bool) -> Void

    var body: some View {
        if !preferences.excludedApps.isEmpty { ShortcutRecorder(shortcut: $preferences.shortcut, recording: recording) }
    }
}

/// Settings that last as long as the check and never reach this Mac's own.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    static func make() throws -> MemoryDefaults {
        guard let defaults = MemoryDefaults(suiteName: nil) else { throw CheckFailure("No settings in memory.") }
        return defaults
    }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
}
