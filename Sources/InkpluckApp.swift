import AppKit
import Observation

@main
enum InkpluckApp {
    static func main() {
        let delegate = InkpluckDelegate()
        NSApplication.shared.delegate = delegate
        // The app keeps its delegate weakly.
        withExtendedLifetime(delegate) { NSApp.run() }
    }
}

@MainActor
private final class InkpluckDelegate: NSObject, NSApplicationDelegate {
    private let preferences = Preferences()
    private let reader = PanelModel(historyStore: HistoryStore())
    private let clips = ClipHistory(store: ClipStore())
    private lazy var model = ClipboardModel(reader: reader, clips: clips, preferences: preferences)
    #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
    private let updates = InkpluckUpdates()
    #else
    // An ad-hoc hardened release cannot load a framework signed by another team.
    private let updates: (any UpdateChecking)? = nil
    #endif
    private lazy var settings = SettingsWindowPresenter(
        model: reader, preferences: preferences, clips: clips, updates: updates)
    private let about = AboutWindowController()
    private let changelogs = ChangelogWindowController()
    private lazy var panel = ClipboardPanel(model: model, actions: WindowActions(
        updates: updates, openSettings: { [unowned self] in open(settings: $0) },
        openAbout: { [unowned self] in openAbout() }, openChangelogs: { [unowned self] in openChangelogs() }))
    private lazy var statusItem = StatusItem(model: model) { [unowned self] in toggleWindow() }
    private lazy var hotKey = HotKey { [unowned self] in toggleWindow() }
    private var quitting = false
    /// The app was asked to quit, and does so once the code that asked has returned.
    private var quitsNext = false

    private func toggleWindow() { panel.toggle(below: statusItem.frame) }

    private func openAbout() {
        panel.close()
        about.show()
    }

    private func openChangelogs() {
        panel.close()
        changelogs.show()
    }

    private func open(settings pane: SettingsPane) {
        panel.close()
        settings.show(pane)
    }

    @objc private func openSettings() { open(settings: .general) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        PictureFile.removeTemporary()
        model.closeWindow = { [panel] in panel.close() }
        reader.captureClip = ClipImport.capture(from:)
        reader.onClip = { [clips, preferences, unowned reader] in
            clips.add($0, from: $1, at: reader.dateForNewClip, limit: preferences.textLimit)
        }
        reader.newestClipDate = { [clips] in clips.clips.map(\.date).max() }
        let front = FrontApp()
        // The window doesn't make Inkpluck the app in front, but while it is open, copies come from there.
        reader.currentSource = { [model] in model.isOpen ? .inkpluck : front.identifier.map(CopySource.init) }
        reader.isExcluded = { [preferences] in front.isOne(of: preferences.excludedApps) }
        reader.noticedCopies = .standard
        clips.start()
        reader.startHistory()
        #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
        updates?.finishEditingForRelaunch = reader.finishEditingForUpdate
        updates?.resumeAfterFailedRelaunch = reader.resumeAfterFailedUpdate
        updates?.start()
        #endif
        Task(name: "Remove old items") { [model] in await model.keepRemovingOldItems() }
        _ = statusItem
        // Otherwise the first opening would have to wait until the whole window is made. The launch itself goes first.
        Task(name: "Prepare the window") {
            try? await Task.sleep(for: .seconds(3))
            if !quitting { panel.prepare(below: statusItem.frame) }
        }
        // The window never has to wait for an app's icon.
        observing { [reader, clips] in
            let sources = Set(clips.clips.compactMap(\.source) + reader.historyEntries.compactMap(\.source))
            for source in sources { _ = AppIdentity.of(source.rawValue) }
        }
        observing { [hotKey, preferences] in hotKey.register(preferences.isTypingShortcut ? nil : preferences.shortcut) }
    }

    /// Inkpluck was opened again, in Finder for example.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !panel.isVisible { toggleWindow() }
        return false
    }

    /// Nobody sees these menus, as Inkpluck stays out of the Dock, but their shortcuts work in all its windows.
    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            item.submenu = NSMenu(title: title)
            item.submenu?.items = items
            menu.addItem(item)
        }
        func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
            NSMenuItem(title: title, action: action, keyEquivalent: key)
        }
        add("Inkpluck", [item("Settings…", #selector(openSettings), ","),
                         item("Hide Inkpluck", #selector(NSApplication.hide(_:)), "h"),
                         item("Quit Inkpluck", #selector(NSApplication.terminate(_:)), "q")])
        // No Undo: a search or a table cell would show its old text but go on with the new one. What can be undone has its own ⌘Z.
        add("Edit", [item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
                     item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a")])
        add("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return menu
    }

    // MARK: Quitting

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        // A button can ask to quit from inside an action on the main queue. Until that returns, nothing else runs on the main
        // actor, and nothing can be saved. So quit from the run loop instead. Logging out asks with an event, which is never
        // inside such an action, and refusing it would stop the logout.
        if !quitsNext, NSAppleEventManager.shared().currentAppleEvent == nil {
            quitsNext = true
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            return .terminateCancel
        }
        quitsNext = false
        quitting = true
        #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
        if updates?.checkpointForQuit({ [self] saved in
            if saved {
                finishQuit()
            } else {
                quitting = false
                Self.replyToQuit(false)
            }
        }) == true {
            return .terminateLater
        }
        #endif
        finishQuit()
        return .terminateLater
    }

    private func finishQuit() {
        // This saves a text being edited. A deleted picture has to leave the history before that stops taking changes.
        panel.close()
        Task(name: "Finish saving before quitting") {
            await reader.stopHistoryCapture()?.value
            await clips.finish()
            Self.replyToQuit(true)
        }
    }

    // AppKit waits for the answer in a run loop of its own, which it may not have started yet.
    private nonisolated static func replyToQuit(_ allow: Bool) {
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, RunLoop.Mode.modalPanel.rawValue as CFString) {
            MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: allow) }
        }
        CFRunLoopWakeUp(loop)
    }
}
