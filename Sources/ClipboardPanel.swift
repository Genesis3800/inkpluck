import AppKit
import SwiftUI

/// The clipboard window: glass below the menu bar icon. It takes the keyboard without making Inkpluck the active app, so the
/// app in front stays there, and it closes when the keyboard goes elsewhere.
final class ClipboardPanel: NSPanel {
    /// How much of the window remains visible while an item is dragged to another app.
    private static let fadedOpacity = 0.34

    private let model: ClipboardModel
    private let actions: WindowActions
    private var host: NSHostingView<ClipboardView>?
    private var icon: CGRect?

    init(model: ClipboardModel, actions: WindowActions = WindowActions()) {
        self.model = model
        self.actions = actions
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Inkpluck"
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        // Hiding Inkpluck would leave the window open but out of sight.
        canHide = false
        // The window's own sheets, popovers and save panels can lose the keyboard too.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardLeft(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        observing { [weak self] in if self?.model.isDragging == true { self?.makeWayForDrag() } }
    }

    override var canBecomeKey: Bool { true }

    // MARK: Opening and closing

    /// What the shortcut and the menu bar icon do. `icon` is nil when the icon isn't on any screen.
    func toggle(below icon: CGRect?) {
        guard attachedSheet == nil else { return }
        guard !isVisible else { return close() }
        guard let screen = NSScreen.screens.first(where: { icon.map($0.frame.intersects) == true }) ?? .main else { return }
        self.icon = icon
        open(PanelLayout(icon: icon, visible: screen.visibleFrame))
    }

    func open(_ layout: PanelLayout) {
        setFrame(layout.window, display: false)
        alphaValue = 1
        // A picture that the window opens with is there at once, without the pane's movement.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.opened()
            show(ClipboardView(model: model, actions: actions, layout: layout))
        }
        // Otherwise the window could appear with what was in it when it closed.
        CATransaction.flush()
        makeKeyAndOrderFront(nil)
    }

    private func show(_ view: ClipboardView) {
        if let host {
            host.rootView = view
        } else {
            host = NSHostingView(rootView: view)
            // The layout decides the window's size, not what is in the window.
            host?.sizingOptions = []
            contentView = host
        }
        host?.layoutSubtreeIfNeeded()
    }

    override func close() {
        guard isVisible else { return }
        super.close()
        model.closed()
    }

    /// Esc, when nothing in the window has used it.
    override func cancelOperation(_ sender: Any?) { model.escape() }

    @objc private func keyboardLeft(_ note: Notification) {
        // Closing gives the keyboard away too, and the window may be open again before the task runs.
        guard isVisible else { return }
        // Which window has the keyboard next is known only after this one has let go of it.
        Task { closeIfLeft() }
    }

    private func closeIfLeft() {
        guard isVisible, !isKeyWindow, attachedSheet == nil, !model.isDragging, NSApp.keyWindow?.parent !== self else { return }
        if let panel = NSApp.windows.first(where: { $0 is NSSavePanel && $0.isVisible }) {
            // Or it would be behind this window.
            panel.level = level
            return
        }
        // A press on the icon closes the window itself. If it were closed already, the press would open it again.
        if NSEvent.pressedMouseButtons != 0, let icon, NSMouseInRect(NSEvent.mouseLocation, icon, false) { return }
        close()
    }

    // MARK: Dragging an item out

    /// The window gives up the room for the pane, so that nothing of it is in the way of a drop, and it fades while the pointer
    /// is outside.
    private func makeWayForDrag() {
        guard let layout = host?.rootView.layout else { return }
        setFrame(layout.list, display: true)
        Task {
            var inside = true
            while model.isDragging {
                if layout.list.contains(NSEvent.mouseLocation) != inside {
                    inside.toggle()
                    animator().alphaValue = inside ? 1 : Self.fadedOpacity
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            // Still open, so nothing took the item.
            guard isVisible else { return }
            setFrame(layout.window, display: true)
            animator().alphaValue = 1
            if !isKeyWindow { makeKey() }
        }
    }
}

/// Runs `apply` now, and again whenever something it read has changed: later in the same turn of the run loop, and so before
/// anything is drawn.
@MainActor
func observing(_ apply: @escaping @MainActor () -> Void) {
    withObservationTracking(apply) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { observing(apply) } }
    }
}
