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
    /// Where typing goes. The field says so itself.
    weak var searchField: NSTextField?
    /// What ⌘S does. Checks replace it, as it asks on the user's screen where to save.
    var savePicture: @MainActor (HistoryEntry, ClipboardModel) -> Void = PictureFile.save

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
        // The window's own sheets and popovers can lose the keyboard too.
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
        guard let layout = layout(below: icon) else { return }
        self.icon = icon
        open(layout)
    }

    private func layout(below icon: CGRect?) -> PanelLayout? {
        Self.layout(below: icon, screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) }, main: NSScreen.main?.visibleFrame)
    }

    /// The list goes on the screen right below the icon. A hidden menu bar puts the icon just above its own screen, where another
    /// screen can stand, and an icon without a place in the menu bar can be anywhere, also low on a screen. Without room for
    /// the list below the icon, it hangs from the right end of the menu bar. AppKit would refuse a window without a height.
    static func layout(below icon: CGRect?, screens: [(frame: CGRect, visible: CGRect)], main: CGRect?) -> PanelLayout? {
        if let icon, let screen = screens.first(where: { $0.frame.contains(CGPoint(x: icon.midX, y: icon.minY - 1)) }) {
            let under = PanelLayout(icon: icon, visible: screen.visible)
            if under.list.height >= PanelMetrics.height / 2 { return under }
        }
        return main.map { PanelLayout(icon: nil, visible: $0) }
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

    /// Makes what is in the window and draws it once, unseen, so that the first opening is as fast as the others. From then on
    /// its rows follow every copy, as they do after a closing. It doesn't count as open, and the keyboard stays where it is.
    func prepare(below icon: CGRect?) {
        if let layout = layout(below: icon) { prepare(layout) }
    }

    func prepare(_ layout: PanelLayout) {
        // Right after a login the icon may not have its place yet. Below where it is then, there can be no room for the list,
        // and AppKit throws an exception at such a frame.
        guard host == nil, !isVisible, layout.list.height > 0 else { return }
        setFrame(layout.window, display: false)
        show(ClipboardView(model: model, actions: actions, layout: layout))
        // AppKit draws a window only when it goes on the screen. So this one does, clear and closed to other apps' recordings,
        // and leaves again. A flush in between would keep it there until the next turn of the run loop.
        let sharing = sharingType
        alphaValue = 0
        sharingType = .none
        orderBack(nil)
        displayIfNeeded()
        orderOut(nil)
        sharingType = sharing
        alphaValue = 1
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

    // MARK: Keys that nothing in the window has used

    /// The keyboard can be in the picture or in the text of the pane. The window's own keys work there too, and letters go to
    /// the search.
    override func keyDown(with event: NSEvent) {
        let key = ClipboardModel.Key(event)
        // Holding a key deletes one item, not one after the other.
        if event.isARepeat, key == .delete || key == .pin { return }
        if let key, model.press(key) { return }
        guard let letter = event.characters?.unicodeScalars.first, letter.value > 0x20, letter.value != 0x7F,
              !(0xF700...0xF8FF).contains(letter.value), event.modifierFlags.isDisjoint(with: [.command, .control]),
              model.editing == nil, let searchField, makeFirstResponder(searchField), let editor = searchField.currentEditor() else {
            return super.keyDown(with: event)
        }
        editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
        editor.keyDown(with: event)
    }

    /// ⌘C with nothing selected where the keyboard is, ⌘Z while Undo is on view, and ⌘S for a picture.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else { return false }
        switch event.characters?.lowercased() {
        case "c" where (firstResponder as? NSTextView)?.selectedRange().length ?? 0 == 0:
            return model.press(.copy)
        case "z" where model.deleted != nil && model.editing == nil:
            model.undoDelete()
            return true
        case "s":
            guard let picture = model.subjectPicture else { return false }
            savePicture(picture, model)
            return true
        default: return false
        }
    }

    override func cancelOperation(_ sender: Any?) { model.escape() }

    @objc private func keyboardLeft(_ note: Notification) {
        // Closing gives the keyboard away too, and the window may be open again before the task runs.
        guard isVisible else { return }
        // Which window has the keyboard next is known only after this one has let go of it.
        Task { closeIfLeft() }
    }

    private func closeIfLeft() {
        guard isVisible, !isKeyWindow, attachedSheet == nil, !model.isDragging, NSApp.keyWindow?.parent !== self else { return }
        // A press on the icon closes the window itself. If it were closed already, the press would open it again.
        if NSEvent.pressedMouseButtons != 0, let icon, NSMouseInRect(NSEvent.mouseLocation, icon, false) { return }
        close()
    }

    // MARK: Dragging an item out

    /// The window gives up the room that it doesn't use, so that nothing of it is in the way of a drop, and it fades while the
    /// pointer is outside.
    private func makeWayForDrag() {
        guard let layout = host?.rootView.layout else { return }
        let visible = layout.visiblePart(paneWidth: layout.paneWidth(model.pane, keepsReaderWidth: model.keepsReaderWidth))
        setFrame(visible, display: true)
        Task {
            var inside = true
            while model.isDragging {
                if visible.contains(NSEvent.mouseLocation) != inside {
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
