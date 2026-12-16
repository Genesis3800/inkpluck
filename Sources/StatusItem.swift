import AppKit

/// Inkpluck's icon in the menu bar. It is highlighted while the window is open, and dimmed while Inkpluck is paused.
@MainActor
final class StatusItem: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: ClipboardModel
    private let clicked: () -> Void

    init(model: ClipboardModel, clicked: @escaping () -> Void) {
        self.model = model
        self.clicked = clicked
        super.init()
        // The name the icon had in Inkpluck 1.0. macOS keeps the place that the user chose for the icon under it.
        item.autosaveName = "Item-0"
        guard let button = item.button else { return }
        button.image = NSImage(named: "InkpluckMenuBar")
        button.setAccessibilityTitle("Inkpluck")
        button.target = self
        button.action = #selector(click)
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        observing { [weak self] in self?.show() }
    }

    /// Where the icon is, or nil while it isn't on any screen.
    var frame: CGRect? {
        guard let frame = item.button?.window?.frame else { return nil }
        return NSScreen.screens.contains { $0.frame.intersects(frame) } ? frame : nil
    }

    @objc private func click() {
        clicked()
        // The button takes its highlight away once the click is over.
        RunLoop.main.perform { MainActor.assumeIsolated { self.show() } }
    }

    private func show() {
        item.button?.appearsDisabled = model.isPaused
        item.button?.highlight(model.isOpen)
    }
}
