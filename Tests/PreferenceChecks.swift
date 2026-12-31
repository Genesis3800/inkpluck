import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
enum PreferenceChecks {
    static func run(directory: URL) async throws {
        try checkSavedChoices()
        try checkTwoCopies()
        try checkShortcutRules()
        try await checkRecorder()
        try await checkExcludedApps(directory: directory)
        try await checkTypedLimit()
        try await checkStorage(directory: directory.appending(path: "storage"))
        try await checkPicturesOverLimit(directory: directory.appending(path: "over-limit"))
        try await checkLargeSizes(directory: directory.appending(path: "sizes"))
        try await checkPicturesFirst(directory: directory.appending(path: "pictures-first"))
        try await checkCopiedWhileClearing(directory: directory.appending(path: "copied-while-clearing"))
        try await checkKeepTime(directory: directory.appending(path: "keep"))
        try await checkKeepTimeElsewhere(directory: directory.appending(path: "keep-elsewhere"))
        try await checkAskingAgain(directory: directory.appending(path: "keep-again"))
        try await checkOneQuestion(directory: directory.appending(path: "keep-waiting"))
    }

    private static func checkSavedChoices() throws {
        let defaults = MemoryDefaults()
        let first = Preferences(defaults: defaults)
        try check(first.shortcut == .standard && first.textLimit == 200 && first.excludedApps == Preferences.usualExcludedApps &&
                  first.opensPaneOnHover && !first.startsWithNewestPicture,
                  "A new user gets ⇧⌘C, 200 texts, the usual password apps left out, and a window that opens with the list alone")
        first.startsWithNewestPicture = true
        try check(Preferences(defaults: defaults).startsWithNewestPicture, "Starting with the newest picture stays on once turned on")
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

    /// Two running copies of Inkpluck share one preferences file.
    private static func checkTwoCopies() throws {
        let file = MemoryDefaults()
        let first = Preferences(defaults: file), second = Preferences(defaults: file)
        first.textLimit = 500
        first.excludedApps.append("app.ledger.desk")
        try check(second.textLimit == 500 && second.excludedApps == Preferences.usualExcludedApps + ["app.ledger.desk"],
                  "A limit and an app left out that are chosen in one running copy count in the other at once")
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
        let preferences = Preferences(defaults: MemoryDefaults())
        let window = PanelWindow(RecorderHost(preferences: preferences), width: 392)
        defer { window.close() }
        func press(_ key: Int, _ modifiers: NSEvent.ModifierFlags = []) throws {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.panel.windowNumber,
                                         context: nil, characters: "x", charactersIgnoringModifiers: "x",
                                         isARepeat: false, keyCode: UInt16(key))
            guard let event else { throw CheckFailure("No key event.") }
            if !window.panel.performKeyEquivalent(with: event) { window.panel.sendEvent(event) }
        }
        /// Inkpluck's own shortcut has to rest exactly while a new one is typed.
        func shows(_ text: String) async throws {
            try await waitUntil("the shortcut button showing \(text)", timeout: .seconds(4)) {
                window.host.layoutSubtreeIfNeeded()
                guard preferences.isTypingShortcut == (text == "Type a shortcut") else { return false }
                let value: String? = accessibilityButton("recordShortcut", in: window.host)?.accessibilityValue?()
                return value == text
            }
        }
        func hint() -> Bool { texts(in: window.host).contains("Press Delete for no shortcut.") }
        func record() async throws {
            guard !hint() else { throw CheckFailure("The hint stays after typing.") }
            try await pressButton("recordShortcut", in: window.host)
            try await shows("Type a shortcut")
            try await waitUntil("how to remove the shortcut", timeout: .seconds(4)) { hint() }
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
        try check(preferences.shortcut == .standard && !hint(), "⌘C is refused with a reason, and the button waits for another key")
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
        try check(!preferences.isTypingShortcut, "Inkpluck's own shortcut rests exactly while a new one is typed")
    }

    private static func checkExcludedApps(directory: URL) async throws {
        let finderName = FileManager.default.displayName(atPath: "/System/Applications/Passwords.app").replacing(".app", with: "")
        try check(AppIdentity.of("com.apple.Passwords").name == finderName &&
                  AppIdentity.of("com.example.1password").name == "1Password",
                  "Apps go by their name in Finder, or by the end of their identifier when they aren't installed")
        let app = directory.appending(path: "Ledger.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "app.ledger.desk", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Info.plist"))
        let preferences = Preferences(defaults: MemoryDefaults())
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
        for id in Preferences.usualExcludedApps { try await remove(AppIdentity.of(id).name) }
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
        try check(texts(in: window.host).contains("A number from 1 to 1000"), "Up to 1000 pictures can be kept, as the hint says")
        func enter(_ text: String) throws {
            guard let field = field(), window.panel.makeFirstResponder(field),
                  let editor = window.panel.firstResponder as? NSTextView else {
                throw CheckFailure("The number field can't be typed in.")
            }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertNewline(nil)
        }
        for invalid in ["0", "-1", "1.5", "1e2", "1001", "ten", String(repeating: "9", count: 50)] {
            try enter(invalid)
            try await ReadingChecks.settle(0.05)
            guard chosen.isEmpty, field() != nil else { throw CheckFailure("The limit \(invalid) was taken.") }
        }
        try enter(" 1000 ")
        try await waitUntil("the menu coming back") { field() == nil }
        try check(chosen == [1000], "A typed limit must be a whole number in range, and is then used once")
    }

    private static func checkStorage(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 5)
        let preferences = Preferences(defaults: MemoryDefaults())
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
        func shownLimit() -> String? {
            window.host.layoutSubtreeIfNeeded()
            // Menu buttons don't tell their names here. The one for texts comes first.
            let menu = elements(in: window.host).first { $0.accessibilityRole?() == .menuButton }
            let value: String? = menu?.accessibilityValue?()
            return value
        }
        try await waitUntil("the limit in Settings", timeout: .seconds(4)) { shownLimit() == "200" }
        storage.limitTexts(to: 5)
        try check(preferences.textLimit == 5 && storage.removal == nil && clips.clips.count == 6,
                  "A limit that removes nothing applies at once, and a pinned text doesn't count")
        try await waitUntil("the new limit in Settings", timeout: .seconds(4)) { shownLimit() == "5" }
        try check(true, "Settings shows the new limit")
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
        guard let dragged = await PictureFile.temporary(stage.model.historyEntries[0], from: stage.model),
              FileManager.default.fileExists(atPath: dragged.path) else { throw CheckFailure("No file for a dragged picture.") }
        try await pressButton("clearEverything", in: window.host)
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("an empty Inkpluck") {
            !stage.model.isChangingHistory && stage.model.historyEntries.isEmpty && clips.clips.isEmpty
        }
        let left = try await stage.store.snapshot().entries
        try check(left.isEmpty && storage.removal == nil && preferences.textLimit == 2 && stage.model.imageLimit == 3,
                  "Clear Everything asks once, then removes pictures, texts and pins, but no settings")
        try check(!FileManager.default.fileExists(atPath: dragged.path), "A picture that was dragged out leaves no file behind either")
        clips.add(.text("Studio lease.pdf"), at: .now, limit: 2)
        try await waitUntil("a new text", timeout: .seconds(5)) { clips.clips.count == 1 }
        try await pressButton("clearEverything", in: window.host)
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("an empty Inkpluck again", timeout: .seconds(4)) { clips.clips.isEmpty }
        try check(storage.removal == nil, "Clear Everything also works with only texts")

        // All that is left was saved by a later version, which has kinds that this one doesn't know.
        func canClear() -> Bool {
            window.host.layoutSubtreeIfNeeded()
            return accessibilityButton("clearEverything", in: window.host)?.isAccessibilityEnabled?() == true
        }
        func files() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: directory.appending(path: "clips"), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        }
        try await waitUntil("nothing to clear") { !canClear() }
        clips.add(.text("Harbour plan"), at: .now, limit: 2)
        for file in try files() {
            let saved = try String(contentsOf: file, encoding: .utf8)
            try saved.replacing("\"kind\":\"text\"", with: "\"kind\":\"snippet\"").write(to: file, atomically: true, encoding: .utf8)
        }
        clips.start()
        let list = ClipboardModel(reader: stage.model, clips: clips, preferences: preferences, pasteboard: stage.board)
        try await waitUntil("something to clear", timeout: .seconds(4)) { canClear() }
        try check(list.isEmpty && clips.notice == nil, "Clear Everything can be used while all that is left is an item of a later version, which the list doesn't show")
        try await pressButton("clearEverything", in: window.host)
        try await waitUntil("a question that says so", timeout: .seconds(4)) {
            guard let question = window.panel.attachedSheet?.contentView else { return false }
            let words: NSTextField? = descendant(of: question) { $0.stringValue == "This removes items that this version can’t show." }
            return words != nil
        }
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("nothing to clear any more", timeout: .seconds(4)) { !clips.hasUnreadable && !stage.model.isChangingHistory && !canClear() }
        try check(try files().map(\.lastPathComponent) == ["index.json"], "It removes that too")
        try check(StorageSettings.Removal.everything(pictures: 1, texts: 2, unreadable: true).details ==
                  "This removes 1 picture and 2 texts, links and files from Inkpluck, also pinned ones. Copied files stay where they are. " +
                  "It also removes items that this version can’t show.", "Beside other items the question names it as well")
        await stage.finish()
        await clips.finish()
    }

    /// More pictures than the saved limit, as an older version can leave them. New ones wait until the oldest are removed.
    private static func checkPicturesOverLimit(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 5)
        let model: PanelModel = stage.model, index = stage.directory.appending(path: "index.json")
        try await waitUntil("five pictures", timeout: .seconds(5)) { model.historySettingsReady && model.historyEntries.count == 5 }
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        saved["preferences"] = ["limit": 3, "isPaused": false]
        try JSONSerialization.data(withJSONObject: saved).write(to: index, options: .atomic)
        _ = await model.refreshHistory()
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        func removeOldest() -> AnyObject? { elements(in: window.host).first { $0.accessibilityLabel?() == "Remove the Oldest…" } }
        try await waitUntil("the line about too many pictures", timeout: .seconds(4)) {
            texts(in: window.host).contains("More than 3 pictures") && removeOldest() != nil
        }
        try check(model.imageLimit == 3, "With more pictures than the saved limit, Settings names that limit")
        try check(texts(in: window.host).contains("They are all still here. New ones are saved once the oldest are removed or you keep more."),
                  "It says that new pictures are saved once the oldest are removed or more are kept")
        guard removeOldest()?.accessibilityPerformPress?() == true else { throw CheckFailure("Could not press Remove the Oldest.") }
        try await waitUntil("the question", timeout: .seconds(4)) { storage.removal != nil }
        try check(storage.removal == .pictures(2), "Remove the Oldest asks to remove the pictures beyond the saved limit")
        try await answer("Remove 2 Pictures", on: window.panel)
        try await waitUntil("three pictures") { !model.isChangingHistory && model.historyEntries.count == 3 }
        try await waitUntil("the line going away", timeout: .seconds(4)) { !texts(in: window.host).contains("More than 3 pictures") }
        try check(model.imageLimit == 3 && model.historyEntries.map(\.id) == stage.ids.suffix(3).reversed() && !model.needsHistoryTrim,
                  "Confirming it keeps the newest pictures, and the line goes away")
        await stage.finish()

        // At the largest limit only removing the oldest makes room.
        let largest = HistorySettings.imageLimits.upperBound, folder = directory.appending(path: "largest")
        let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 0)))
        _ = try await HistoryChecks.seedArchive(pixels, directory: folder, count: largest + 2, limit: largest)
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let full = PinChecks.makeModel(folder, board)
        full.startHistory()
        let settings = StorageSettings(model: full, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let pane = PanelWindow(StorageSettingsView(storage: settings), width: 392)
        defer { pane.close() }
        try await waitUntil("the line about too many pictures at the largest limit", timeout: .seconds(10)) {
            texts(in: pane.host).contains("More than \(largest.formatted()) pictures")
        }
        try check(texts(in: pane.host).contains("They are all still here. New ones are saved once the oldest are removed.") &&
                  full.historyNotice == "Remove the oldest pictures in Settings to save new ones.",
                  "At the largest limit Settings and the list only say to remove the oldest")
        await full.finishHistory()
        await clips.finish()
    }

    /// An index of texts that was changed by hand can hold a size near the largest number. Storage adds the pictures to it.
    private static func checkLargeSizes(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 1)
        let folder = directory.appending(path: "clips"), index = folder.appending(path: "index.json")
        _ = try ClipStore(directory: folder).add(.text("Harbour plan"), at: .now, limit: 200)
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        saved["rows"] = (saved["rows"] as? [[String: Any]] ?? []).map { $0.merging(["storedBytes": Int64.max]) { $1 } }
        try JSONSerialization.data(withJSONObject: saved).write(to: index)
        let clips = ClipHistory(store: ClipStore(directory: folder))
        clips.start()
        try await waitUntil("a picture and a text", timeout: .seconds(5)) { clips.isReady && (stage.model.storageBytes ?? 0) > 0 }
        let storage = StorageSettings(model: stage.model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        try check(clips.usedBytes == .max && window.hasElement(labelled: "Text, links and files"),
                  "Storage shows pictures beside texts whose size is near the largest number, and doesn't stop Inkpluck")
        await stage.finish()
        await clips.finish()
    }

    /// Clear Everything removes the pictures first, and the texts only once the pictures are gone.
    private static func checkPicturesFirst(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 3)
        let model: PanelModel = stage.model, files = FileManager.default
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        for number in 1...2 { clips.add(.text("Harbour Ferries timetable \(number)"), at: .now - Double(number), limit: 200) }
        try await waitUntil("three pictures and two texts", timeout: .seconds(5)) {
            model.historySettingsReady && model.historyEntries.count == 3 && clips.clips.count == 2
        }
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        func ask() async throws {
            try await pressButton("clearEverything", in: window.host)
            try await waitUntil("the question", timeout: .seconds(4)) { window.panel.attachedSheet != nil }
        }
        func isKept(pictures: Int) -> Bool { clips.clips.count == 2 && model.historyEntries.count == pictures }

        // Another running copy saves a picture while the question is open.
        try await ask()
        _ = try await stage.store.insert(try await ImageImport.decode(.bytes(ReadingStage.picture(number: 3))), at: .now)
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("the question about four pictures", timeout: .seconds(4)) {
            window.panel.attachedSheet != nil && model.historyEntries.count == 4 && !model.isChangingHistory
        }
        try check(isKept(pictures: 4) && storage.removal == .everything(pictures: 4, texts: 2),
                  "When a picture has come since Clear Everything asked, it asks again before anything goes")
        try await answer("Cancel", on: window.panel)
        try check(isKept(pictures: 4), "Cancel then keeps the texts too")

        // One picture's file is locked, as Finder's Locked box does.
        let locked = stage.directory.appending(path: "entry-\(model.historyEntries[0].id.uuidString)/image.png")
        try files.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        try await ask()
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("the error") { !model.isChangingHistory && model.settingsError != nil }
        try check(isKept(pictures: 4) && model.settingsError?.hasPrefix("Couldn’t update image history.") == true,
                  "When a picture can't be removed, the texts stay as well, and Storage says why")
        try files.setAttributes([.immutable: false], ofItemAtPath: locked.path)

        // An update's Install and Relaunch starts, and then fails.
        try await ask()
        try await model.finishEditingForUpdate()
        try await waitUntil("the question to go", timeout: .seconds(4)) { window.panel.attachedSheet == nil }
        await storage.confirm()
        try check(storage.removal == nil && isKept(pictures: 4), "While an update is being installed the question goes away, and nothing is removed")
        model.resumeAfterFailedUpdate()
        try await waitUntil("the question again", timeout: .seconds(4)) { window.panel.attachedSheet != nil }
        try check(storage.removal == .everything(pictures: 4, texts: 2), "If the update fails, the question is back")

        // Saving copies is being paused, which waits while another running copy holds the history.
        let lock = try HeldLock(stage.directory.appending(path: ".lock"))
        defer { lock.release() }
        let pausing = Task.immediate { await model.setAutomaticCollection(false) }
        try await waitUntil("the pause to wait") { model.isChangingHistory }
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("the question saying that history is busy", timeout: .seconds(4)) {
            guard let question = window.panel.attachedSheet?.contentView else { return false }
            let words: NSTextField? = descendant(of: question) {
                $0.stringValue.hasPrefix("History is being updated, so nothing was removed. Try again in a moment. This removes 4 pictures")
            }
            return words != nil
        }
        try check(isKept(pictures: 4) && storage.removal == .everything(pictures: 4, texts: 2),
                  "When history is busy nothing is removed, and the question stays and says so")
        lock.release()
        await pausing.value
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("an empty Inkpluck", timeout: .seconds(4)) {
            !model.isChangingHistory && model.historyEntries.isEmpty && clips.clips.isEmpty
        }
        try check(storage.removal == nil && model.settingsError == nil, "Once history is free, the same question removes the pictures and then the texts")
        await stage.finish()
        await clips.finish()
    }

    /// A text copied while Clear Everything removes the pictures wasn't in the question, so it stays.
    private static func checkCopiedWhileClearing(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 2)
        let model: PanelModel = stage.model, folder = directory.appending(path: "clips")
        let clips = ClipHistory(store: ClipStore(directory: folder))
        clips.start()
        for number in 1...2 { clips.add(.text("Harbour Ferries timetable \(number)"), at: .now - Double(number), limit: 200) }
        clips.setPin(0, for: clips.clips[1].id)
        try await waitUntil("two pictures and two texts", timeout: .seconds(5)) {
            model.historySettingsReady && model.historyEntries.count == 2 && clips.clips.count == 2
        }
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        try await pressButton("clearEverything", in: window.host)
        try await waitUntil("the question", timeout: .seconds(4)) { window.panel.attachedSheet != nil }
        // Another running copy holds the history, so the pictures wait.
        let lock = try HeldLock(stage.directory.appending(path: ".lock"))
        defer { lock.release() }
        try await answer("Clear Everything", on: window.panel)
        try await waitUntil("the pictures to wait") { model.isChangingHistory }
        clips.add(.text("Skerry Island ferry at noon"), at: .now, limit: 200)
        lock.release()
        try await waitUntil("the pictures and the texts of the question to go", timeout: .seconds(4)) {
            !model.isChangingHistory && model.historyEntries.isEmpty && clips.clips.count == 1
        }
        let later = ClipHistory(store: ClipStore(directory: folder))
        later.start()
        try check(clips.clips.map(\.title) == ["Skerry Island ferry at noon"] && later.clips == clips.clips
                      && later.text(of: clips.clips[0].id) == "Skerry Island ferry at noon" && storage.removal == nil && model.settingsError == nil,
                  "A text copied while Clear Everything removes the pictures stays, with its file, and the others go, also a pinned one")
        await stage.finish()
        await clips.finish()
    }

    private static func checkKeepTime(directory: URL) async throws {
        // The pictures are from 2001.
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 3)
        let model: PanelModel = stage.model
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        for days in [50, 40, 3, 0.5] { clips.add(.text("From \(days) days ago"), at: .now - days * 86_400, limit: 200) }
        try await waitUntil("four texts and three pictures", timeout: .seconds(5)) {
            clips.isReady && clips.clips.count == 4 && model.historySettingsReady
        }
        clips.setPin(0, for: clips.clips[3].id)
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        func asks(_ words: String) async throws {
            try await waitUntil(words, timeout: .seconds(4)) {
                guard let question = window.panel.attachedSheet?.contentView else { return false }
                let found: NSTextField? = descendant(of: question) { $0.stringValue == words }
                return found != nil
            }
        }
        await storage.keep(for: .month)
        try await asks("Remove 4 items older than a month?")
        try await answer("Cancel", on: window.panel)
        try check(model.keepTime == .forever && clips.clips.count == 4 && model.historyEntries.count == 3,
                  "A new user keeps everything forever. A time that removes items asks first, and Cancel keeps everything as it was")
        await storage.keep(for: .month)
        try await answer("Remove 4 Items", on: window.panel)
        try await waitUntil("the old items to go", timeout: .seconds(4)) { clips.clips.count == 3 && model.historyEntries.isEmpty }
        try check(model.keepTime == .month && clips.clips.map(\.title) == ["From 0.5 days ago", "From 3.0 days ago", "From 50.0 days ago"],
                  "Confirm removes old texts and pictures, but nothing that is pinned")
        await storage.keep(for: .week)
        try check(model.keepTime == .week && stage.store.settings().keepTime == .week && storage.removal == nil,
                  "A time that removes nothing applies at once, also on disk")
        await storage.keep(for: .day)
        try await asks("Remove 1 item older than a day?")
        try await answer("Remove Item", on: window.panel)
        try await waitUntil("one more to go", timeout: .seconds(4)) { clips.clips.count == 2 }
        await storage.keep(for: .forever)
        try check(model.keepTime == .forever && storage.removal == nil, "So does Forever")

        // Fewer pictures are asked about while old items are still being removed.
        for number in 7...8 { _ = try await stage.store.insert(ImageImport.decode(.bytes(ReadingStage.picture(number: number))), at: .now) }
        _ = await model.refreshHistory()
        clips.add(.text("From 2 days ago"), at: .now - 2 * 86_400, limit: 200)
        // A copy goes at the top, so only its file can make it older than the texts there.
        _ = try ClipStore(directory: directory.appending(path: "clips")).update(clips.clips[0].id) { $0.clip.date = .now - 2 * 86_400 }
        clips.refresh()
        await storage.keep(for: .day)
        let confirming = Task.immediate { await storage.confirm() }
        await model.requestImageLimit(1)
        await confirming.value
        try check(model.imageLimit == 20 && model.historyEntries.count == 2 && storage.removal == .pictures(1),
                  "Confirming one question doesn't answer another one that came up meanwhile")
        storage.cancel()
        await stage.finish()
        await clips.finish()
    }

    /// Another running copy pins items, and 1.0.0 drops the pins of pictures together with the choice.
    private static func checkKeepTimeElsewhere(directory: URL) async throws {
        // The pictures are from 2001.
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 2)
        let model: PanelModel = stage.model, index = stage.directory.appending(path: "index.json")
        let folder = directory.appending(path: "clips")
        let clips = ClipHistory(store: ClipStore(directory: folder)), other = ClipHistory(store: ClipStore(directory: folder))
        clips.start()
        for title in ["Pinned before", "Pinned meanwhile", "Old Quay"] { clips.add(.text(title), at: .now - 2 * 86_400, limit: 200) }
        try await waitUntil("three texts and two pictures", timeout: .seconds(5)) { model.historyEntries.count == 2 && clips.clips.count == 3 }
        for (place, id) in stage.ids.enumerated() { await model.pinImage(id, at: Double(place)) }
        let defaults = MemoryDefaults()
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: defaults), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        func pinElsewhere(_ title: String) {
            other.refresh()
            if let id = other.clips.first(where: { $0.title == title })?.id { other.setPin(0, for: id) }
        }
        pinElsewhere("Pinned before")
        await storage.keep(for: .day)
        try check(storage.removal == .old(2, .day), "Settings counts what is old on disk, so not what another running copy has pinned")
        pinElsewhere("Pinned meanwhile")
        await storage.confirm()
        let kept = try ClipStore(directory: folder).snapshot().clips.map(\.title)
        try check(Set(kept) == ["Pinned before", "Pinned meanwhile"] && model.keepTime == .day,
                  "What another running copy pins while Settings asks stays too")

        try PinChecks.OldIndex.visit(index)
        await storage.keep(for: .week)
        try check(storage.removal == .old(2, .week), "Pictures whose pins 1.0.0 dropped are counted too")
        storage.cancel()
        let later = StorageSettings(model: model, preferences: Preferences(defaults: defaults), clips: clips)
        let relaunched = PanelWindow(StorageSettingsView(storage: later), width: 392)
        defer { relaunched.close() }
        func lines() -> [String] { [window, relaunched].flatMap { texts(in: $0.host) }.filter { $0.hasPrefix("Your choice, ") } }
        try await waitUntil("the lines about the choice", timeout: .seconds(4)) {
            lines() == Array(repeating: "Your choice, A Day, was reset. Choose again.", count: 2)
        }
        try check(model.keepTime == .forever, "When 1.0.0 drops the choice, nothing goes for its age, and Settings says so, also after a relaunch")
        await storage.keep(for: .week)
        await storage.confirm()
        try await waitUntil("the lines going away", timeout: .seconds(4)) { lines().isEmpty }
        try check(model.keepTime == .week && model.historyEntries.isEmpty, "Choosing again takes the line away")
        await storage.keep(for: .forever)
        try PinChecks.OldIndex.visit(index)
        _ = await model.refreshHistory()
        try await ReadingChecks.settle(0.2)
        try check(lines().isEmpty, "After Forever there is nothing to choose again")
        await stage.finish()
        await clips.finish()
    }

    /// By the time the user answers, more can be old, or 1.0.0 may have dropped the pins of pictures.
    private static func checkAskingAgain(directory: URL) async throws {
        // The pictures are from 2001.
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 2)
        let model: PanelModel = stage.model, pinned = stage.ids[0], folder = directory.appending(path: "clips")
        let clips = InterruptedClips(store: ClipStore(directory: folder)), other = ClipStore(directory: folder)
        func visitOldVersion() throws { try PinChecks.OldIndex.visit(stage.directory.appending(path: "index.json")) }
        clips.start()
        clips.add(.text("Old Quay"), at: .now - 2 * 86_400, limit: 200)
        try await waitUntil("a text and two pictures") { model.historyEntries.count == 2 && clips.clips.count == 1 }
        await model.pinImage(pinned, at: 0)
        let storage = StorageSettings(model: model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        /// Answers the question, and tells whether it is followed by one about three items, with nothing gone or saved so far.
        func asksAgain(after button: String) async throws -> Bool {
            try await answer(button, on: window.panel)
            try await waitUntil("another question") { window.panel.attachedSheet != nil }
            let saved = try await stage.store.snapshot()
            return storage.removal == .old(3, .day) && saved.entries.count == 2 && saved.settings.keepTime == nil
        }
        await storage.keep(for: .day)
        _ = try other.add(.text("Skerry"), at: .now - 2 * 86_400, limit: 200)
        try check(try await asksAgain(after: "Remove 2 Items") && clips.clips.count == 2,
                  "If more has become old while Settings asks, it asks again with the new number")
        _ = try other.add(.text("Old Quay"), at: .now, limit: 200)
        try visitOldVersion()
        try check(try await asksAgain(after: "Remove 3 Items"), "It also does if 1.0.0 has dropped a pin, even when the number is the same")

        try await answer("Cancel", on: window.panel)
        await model.pinImage(pinned, at: 0)
        await storage.keep(for: .day)
        clips.interrupt = visitOldVersion
        try await answer("Remove 2 Items", on: window.panel)
        try await waitUntil("the old items to go") { clips.clips.count == 1 && model.historyEntries.count < 2 }
        try check(model.historyEntries.map(\.id) == [pinned] && model.keepTime == .day && storage.removal == nil,
                  "An answer never takes a picture that was pinned when Settings asked, also if its pin is dropped at the last moment")
        /// Whether the picture is still there, and pinned, after Inkpluck's next look for old items.
        func staysPinned() async throws -> Bool {
            clips.interrupt = {}
            let clock = ManualReadingClock()
            let list = ClipboardModel(reader: model, clips: clips, preferences: storage.preferences, pasteboard: stage.board, clock: clock)
            let removing = Task { await list.keepRemovingOldItems() }
            try await waitUntil("the look for old items") { clock.sleepers(until: 60) == 1 }
            removing.cancel()
            try await clock.pass(60)
            let saved = try await stage.store.snapshot().entries
            return saved.map(\.id) == [pinned] && saved[0].pin == 0
        }
        try check(try await staysPinned(), "Nor is it gone a minute later")
        clips.interrupt = visitOldVersion
        await storage.keep(for: .week)
        let isUnasked = storage.removal == nil && model.keepTime == .week
        try check(try await staysPinned() && isUnasked, "It also stays when nothing is old, so that nothing is asked")
        await stage.finish()
        await clips.finish()
    }

    /// What Storage changes waits until copied pictures have been saved. Here something else holds the history's lock.
    private static func checkOneQuestion(directory: URL) async throws {
        let stage = try await ReadingStage(directory.appending(path: "images"), images: 2)
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        try await waitUntil("two pictures") { clips.isReady && stage.model.historyEntries.count == 2 }
        let storage = StorageSettings(model: stage.model, preferences: Preferences(defaults: MemoryDefaults()), clips: clips)
        let window = PanelWindow(StorageSettingsView(storage: storage), width: 392)
        defer { window.close() }
        /// Whether the pane's menus and buttons can be used: only true or only false if that is the same for all of them.
        func canBeUsed() -> Set<Bool?> {
            window.host.layoutSubtreeIfNeeded()
            return Set(elements(in: window.host).filter { [.menuButton, .button].contains($0.accessibilityRole?()) }.map { $0.isAccessibilityEnabled?() })
        }
        try await waitUntil("the pane") { canBeUsed() == [true] }
        let file = stage.directory.appending(path: ".lock")
        var lock = try HeldLock(file)
        defer { lock.release() }
        let limiting = Task.immediate { await storage.limitPictures(to: 30) }
        try await waitUntil("the pane to wait for the limit") { canBeUsed() == [false] }
        lock.release()
        await limiting.value
        try await waitUntil("the pane after the limit") { canBeUsed() == [true] }
        lock = try HeldLock(file)
        let choosing = Task.immediate { await storage.keep(for: .week) }
        try await waitUntil("the pane to wait for the old items") { canBeUsed() == [false] }
        try check(storage.removal == nil, "Nothing in Storage can be used while pictures are changed or old items looked for, as that can end in a question")
        storage.clearEverything()
        lock.release()
        await choosing.value
        try check(storage.removal == .everything(pictures: 2, texts: 0), "A question that has come up meanwhile stays")
        try await answer("Cancel", on: window.panel)
        try await waitUntil("the pane after the question") { canBeUsed() == [true] }
        try check(stage.model.keepTime == .forever && storage.removal == nil, "After it the pane can be used again")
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

/// Lets something else happen right after the texts were read again.
private final class InterruptedClips: ClipHistory {
    var interrupt: () throws -> Void = {}
    override func refresh() {
        super.refresh()
        try? interrupt()
    }
}

/// The shortcut's setting, which goes away once no app is excluded.
private struct RecorderHost: View {
    let preferences: Preferences

    var body: some View {
        if !preferences.excludedApps.isEmpty { ShortcutRecorder(preferences: preferences) }
    }
}
