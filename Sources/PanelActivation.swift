import AppKit
import SwiftUI

/// macOS sends trackpad pinches only to the active app, and the menu bar panel opens without making Inkpluck active. So a
/// click in the screenshot area makes Inkpluck active, and when the panel closes the focus goes back to the app that had it.
/// Asking on the click rather than as the panel opens means macOS grants it: the click came to Inkpluck's own window.
enum PanelActivation {
    /// Posted by the screenshot when it is clicked, with its window as the object.
    static let screenshotClicked = Notification.Name("InkpluckScreenshotClicked")

    /// Whether to give the focus back to the app that was in front when the panel opened. Not when Inkpluck is no longer
    /// active, as after a click on another app, which is then in front already; not when that app has quit; and not while
    /// another Inkpluck window shows, such as Settings, About, the Changelogs or Sparkle's.
    static func givesFocusBack(isActive: Bool, previousQuit: Bool, windows: [(isVisible: Bool, isTitled: Bool)]) -> Bool {
        isActive && !previousQuit && !windows.contains { $0.isVisible && $0.isTitled }
    }

    /// The app in front when the panel opens is remembered, unless that is Inkpluck itself, as when the panel opens again
    /// before the focus has gone back.
    static func remembers(frontmost: pid_t?, own: pid_t) -> Bool {
        frontmost.map { $0 != own } ?? false
    }

    /// How long the focus waits before it goes back as the panel closes. Not at all after Return or ⌘1 to ⌘9: no other window
    /// follows them, and the next key, such as ⌘V, is meant for the app in front.
    static func waitBeforeFocusGoesBack(closedByKey: Bool) -> Duration {
        closedByKey ? .zero : .milliseconds(150)
    }
}

/// Makes Inkpluck the active app when the screenshot in the menu bar panel it sits in is clicked, and gives the focus back
/// when the panel closes.
struct PanelActivator: NSViewRepresentable {
    /// Whether the panel closed after Return or ⌘1 to ⌘9.
    let closedByKey: () -> Bool

    final class Activator: NSView {
        var closedByKey: () -> Bool = { false }
        private var open = false
        /// Whether a click on the screenshot asked to make Inkpluck active since the panel opened.
        private var activated = false
        private var previous: NSRunningApplication?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(closing(_:)), name: NSWindow.willCloseNotification, object: window)
            center.addObserver(self, selector: #selector(screenshotClicked(_:)), name: PanelActivation.screenshotClicked, object: window)
            Task { @MainActor [weak self] in self?.refresh() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { setOpen(false) }
        }

        private func refresh() { setOpen(window?.isVisible == true) }
        @objc private func visibilityChanged(_ note: Notification) { refresh() }
        @objc private func closing(_ note: Notification) { setOpen(false) }

        @objc private func screenshotClicked(_ note: Notification) {
            guard open else { return }
            let own = ProcessInfo.processInfo.processIdentifier
            let front = NSWorkspace.shared.frontmostApplication
            if PanelActivation.remembers(frontmost: front?.processIdentifier, own: own) { previous = front }
            activated = true
            // macOS can refuse a plain request from the menu bar panel. One made on behalf of the app in front, in answer to
            // a click in Inkpluck's own window, it grants.
            if let front, front.processIdentifier != own, NSRunningApplication.current.activate(from: front, options: []) { return }
            NSApp.activate()
        }

        private func setOpen(_ isOpen: Bool) {
            guard isOpen != open else { return }
            open = isOpen
            if isOpen {
                let front = NSWorkspace.shared.frontmostApplication
                // When the panel opens again before the focus went back, Inkpluck is in front and the app from the first
                // opening stays remembered.
                if PanelActivation.remembers(frontmost: front?.processIdentifier, own: ProcessInfo.processInfo.processIdentifier) {
                    previous = front
                    activated = false
                }
                return
            }
            // Without a click on the screenshot Inkpluck never asked to be active, so the focus is still where it was.
            guard activated, let previous else {
                previous = nil
                return
            }
            let panel = window, wait = PanelActivation.waitBeforeFocusGoesBack(closedByKey: closedByKey())
            // Settings, About, the Changelogs and Sparkle's windows open right after the panel closes for them, and a click
            // on another app makes that app active just as the panel closes. Let both settle first.
            Task { @MainActor [weak self, weak panel] in
                if wait > .zero { try? await Task.sleep(for: wait) }
                // macOS reports the panel's closing and opening late, so it may already be showing again. The focus then
                // goes back when it closes again.
                guard self?.open != true, panel?.isVisible != true else { return }
                if let self {
                    guard self.previous === previous else { return }
                    self.previous = nil
                    self.activated = false
                }
                let windows = NSApp.windows.filter { $0 !== panel }.map { (isVisible: $0.isVisible, isTitled: $0.styleMask.contains(.titled)) }
                guard PanelActivation.givesFocusBack(isActive: NSApp.isActive, previousQuit: previous.isTerminated, windows: windows) else { return }
                NSApp.yieldActivation(to: previous)
                previous.activate(from: .current)
            }
        }
    }

    func makeNSView(context: Context) -> Activator {
        let activator = Activator()
        activator.closedByKey = closedByKey
        return activator
    }

    func updateNSView(_ activator: Activator, context: Context) { activator.closedByKey = closedByKey }
    static func dismantleNSView(_ activator: Activator, coordinator: ()) { NotificationCenter.default.removeObserver(activator) }
}
