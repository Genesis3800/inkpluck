import AppKit

/// Draws and hit-tests precise character selections in source-image coordinates.
@MainActor
final class FragmentSelectionView: NSView {
    var map: FragmentMap?
    var sourceSize = CGSize.zero
    var spans: [FragmentSpan] = [] {
        didSet { needsDisplay = true }
    }
    var unmappedAddition: () -> Void = {}
    var commitFragment: (FragmentSpan, Bool) -> Void = { _, _ in }
    var copyFragments: () -> Void = {}

    private struct Drag {
        let start: CGPoint
        let anchor: Int
        let appending: Bool
        var moved = false
        var lastEnd: Int?
        var span: FragmentSpan?
    }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The NSImageView scales its centered image proportionally; OCR coordinates are bitmap pixels.
    private var imageRect: CGRect {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return .zero }
        let scale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
        let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private func pixels(at point: CGPoint) -> CGPoint {
        let rect = imageRect
        return CGPoint(x: (point.x - rect.minX) * sourceSize.width / rect.width,
                       y: (point.y - rect.minY) * sourceSize.height / rect.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return imageRect.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(start) else { return }
        guard let anchor = map?.caret(at: pixels(at: start), nearest: false) else {
            if event.modifierFlags.contains(.command), !spans.isEmpty { unmappedAddition() }
            return
        }
        window?.makeFirstResponder(self)
        drag = Drag(start: start, anchor: anchor, appending: event.modifierFlags.contains(.command))
    }

    override func mouseDragged(with event: NSEvent) {
        if drag != nil { autoscroll(with: event) }
        updateDrag(with: event)
    }

    private func updateDrag(with event: NSEvent) {
        guard var current = drag, let map, !imageRect.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        let end = map.caret(at: pixels(at: point), nearest: true)
        if !current.moved {
            // A single character in a scaled-down screenshot can be less than two points wide.
            let crossedCaret = event.type == .leftMouseDragged && end != nil && end != current.anchor
            let startInWindow = convert(current.start, to: nil)
            let movement = hypot(event.locationInWindow.x - startInWindow.x, event.locationInWindow.y - startInWindow.y)
            guard crossedCaret || movement >= 2 else { return }
            current.moved = true
        }
        if let end, end != current.lastEnd {
            current.lastEnd = end
            let range = min(current.anchor, end)..<max(current.anchor, end)
            current.span = map.span(in: range)
        }
        drag = current
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        updateDrag(with: event)
        guard let current = drag else { return }
        cancelGesture()
        let selected = current.moved ? current.span : map?.word(at: pixels(at: current.start))
        if let selected { commitFragment(selected, current.appending) }
    }

    func cancelGesture() {
        drag = nil
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if window?.firstResponder === self, !spans.isEmpty,
           modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyFragments()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func copy(_ sender: Any?) {
        if !spans.isEmpty { copyFragments() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !spans.isEmpty else { return nil }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Copy Selection", action: #selector(copy(_:)), keyEquivalent: "")
        item.target = self
        return menu
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = imageRect
        guard !rect.isEmpty else { return }
        let scale = rect.width / sourceSize.width
        // Keep selection outlines and order badges legible at every scroll-view magnification.
        let unit = 1 / max(0.0001, convert(CGSize(width: 1, height: 1), to: nil).width)
        var visible = spans
        if let current = drag, current.moved {
            if !current.appending { visible.removeAll() }
            if let preview = current.span { visible.append(preview) }
        }
        for (index, span) in visible.enumerated() {
            for (line, box) in span.boxes.enumerated() {
                let region = CGRect(x: rect.minX + box.minX * scale, y: rect.minY + box.minY * scale,
                                    width: box.width * scale, height: box.height * scale)
                let outline = NSBezierPath(roundedRect: region, xRadius: 2 * unit, yRadius: 2 * unit)
                outline.lineWidth = unit
                NSColor.selectedTextBackgroundColor.withAlphaComponent(0.45).setFill()
                outline.fill()
                NSColor.controlAccentColor.setStroke()
                outline.stroke()
                if line == 0 { drawNumber(index + 1, beside: region, unit: unit) }
            }
        }
    }

    private func drawNumber(_ number: Int, beside region: CGRect, unit: CGFloat) {
        let label = String(number) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10 * unit, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        let textSize = label.size(withAttributes: attributes)
        let width = max(14 * unit, textSize.width + 6 * unit)
        let badge = CGRect(x: max(bounds.minX, region.minX - width - 2 * unit),
                           y: min(max(bounds.minY, region.minY), max(bounds.minY, bounds.maxY - 14 * unit)),
                           width: width, height: 14 * unit)
        let outline = NSBezierPath(roundedRect: badge, xRadius: 4 * unit, yRadius: 4 * unit)
        outline.lineWidth = unit
        NSColor.controlBackgroundColor.setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.stroke()
        label.draw(at: CGPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2),
                   withAttributes: attributes)
    }
}
