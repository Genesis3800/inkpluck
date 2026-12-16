import AppKit
import Observation
import SwiftUI

enum SettingsPane: Hashable {
    case general, storage, privacy
}

@MainActor @Observable
final class SettingsNavigation {
    var pane: SettingsPane = .general
}

/// The menu-bar app has no document window to activate when settings are requested.
@MainActor
final class SettingsWindowPresenter: NSObject, NSWindowDelegate {
    private let model: PanelModel
    private let preferences: Preferences
    private let clips: ClipHistory
    private let loginItem: LoginItem
    private let updates: (any UpdateChecking)?
    private let recordingShortcut: (Bool) -> Void
    private let navigation = SettingsNavigation()
    private var window: NSWindow?

    /// `recordingShortcut` is told when the user starts and stops typing a new shortcut, as the current one must not open
    /// Inkpluck meanwhile.
    init(model: PanelModel, preferences: Preferences, clips: ClipHistory, loginItem: LoginItem = LoginItem(),
         updates: (any UpdateChecking)? = nil, recordingShortcut: @escaping (Bool) -> Void = { _ in }) {
        self.model = model
        self.preferences = preferences
        self.clips = clips
        self.loginItem = loginItem
        self.updates = updates
        self.recordingShortcut = recordingShortcut
    }

    func show(_ pane: SettingsPane) {
        if let window {
            if window.attachedSheet == nil, model.storageConfirmation == nil, navigation.pane != pane {
                model.cancelStorageChange()
                navigation.pane = pane
            }
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        navigation.pane = pane
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
        let size = CGSize(width: min(420, screen.width - 24), height: min(400, screen.height - 64))
        let window = InkpluckWindow(contentRect: CGRect(origin: .zero, size: size),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                    backing: .buffered, defer: false)
        window.title = "Inkpluck Settings"
        window.identifier = NSUserInterfaceItemIdentifier("InkpluckSettings")
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = NSHostingView(rootView: InkpluckSettingsView(model: model, preferences: preferences, clips: clips,
                                                                          loginItem: loginItem, navigation: navigation,
                                                                          updates: updates, recordingShortcut: recordingShortcut))
        window.setContentSize(size)
        window.contentMinSize = CGSize(width: min(365, size.width), height: min(290, size.height))
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { loginItem.refresh() }

    /// Quitting, for example to install an update, doesn't wait for an answer. The change is then not made.
    func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
        sheet.preventsApplicationTerminationWhenModal = false
        return rect
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelStorageChange()
        window = nil
    }
}
