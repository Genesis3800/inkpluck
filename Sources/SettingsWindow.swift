import AppKit
import Observation
import SwiftUI

enum SettingsPane: Hashable {
    case general, storage
}

@MainActor @Observable
final class SettingsNavigation {
    var pane: SettingsPane = .general
}

/// The menu-bar app has no document window to activate when settings are requested.
@MainActor
final class SettingsWindowPresenter: NSObject, NSWindowDelegate {
    private let model: PanelModel
    private let loginItem: LoginItem
    private let updates: (any UpdateChecking)?
    private let navigation = SettingsNavigation()
    private var window: NSWindow?

    init(model: PanelModel, loginItem: LoginItem = LoginItem(), updates: (any UpdateChecking)? = nil) {
        self.model = model
        self.loginItem = loginItem
        self.updates = updates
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
        let size = CGSize(width: min(520, screen.width - 24), height: min(385, screen.height - 64))
        let window = InkpluckWindow(contentRect: CGRect(origin: .zero, size: size),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                    backing: .buffered, defer: false)
        window.title = "Inkpluck Settings"
        window.identifier = NSUserInterfaceItemIdentifier("PicTexterSettings")
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = NSHostingView(rootView: InkpluckSettingsView(model: model, loginItem: loginItem,
                                                                          navigation: navigation, updates: updates))
        window.setContentSize(size)
        window.contentMinSize = CGSize(width: min(365, size.width), height: min(290, size.height))
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { loginItem.refresh() }

    func windowWillClose(_ notification: Notification) {
        model.cancelStorageChange()
        window = nil
    }
}
