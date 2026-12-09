import AppKit

struct FragmentHighlight: Equatable {
    let id: UUID
    let span: FragmentSpan
}

struct CanvasRowSelection {
    let tables: [DocumentTable]
    let tableID: String?
    let rows: Set<Int>
    let commit: (String, ClosedRange<Int>, Bool) -> Void
}

/// Draws and hit-tests precise character selections in source-image coordinates.
@MainActor
final class FragmentSelectionView: NSView {
    var map: FragmentMap?
    var sourceSize = CGSize.zero
    var highlights: [FragmentHighlight] = [] {
        didSet { needsDisplay = true }
    }
    var unmappedAddition: () -> Void = {}
    var beginTextInteraction: () -> Void = {}
    var commitFragment: (FragmentSpan, Bool) -> Void = { _, _ in }
    var removeFragment: (UUID) -> Void = { _ in }
    var copyFragments: () -> Void = {}
    var rowSelection: CanvasRowSelection? {
        didSet { if oldValue != nil || rowSelection != nil { needsDisplay = true } }
    }

    private struct Drag {
        let start: CGPoint
        let anchor: Int
        let appending: Bool
        var moved = false
        var lastEnd: Int?
        var span: FragmentSpan?
    }
    private var drag: Drag?
    private struct RowDrag {
        let tableID: String
        let anchor: Int
        var end: Int
        let additive: Bool
        var range: ClosedRange<Int> { min(anchor, end)...max(anchor, end) }
    }
    private var rowDrag: RowDrag?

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
        guard bounds.contains(local) else { return nil }
        // A badge can extend into the letterbox beside a fitted screenshot.
        return imageRect.contains(local) || highlight(at: local) != nil ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(start) else { return }
        if let rowSelection {
            let point = pixels(at: start)
            guard let table = rowSelection.tables.first(where: { $0.bounds.contains(point) }),
                  let row = nearestRow(in: table, to: point.y) else { return }
            let additive = event.modifierFlags.contains(.command)
            guard !additive || rowSelection.rows.isEmpty || rowSelection.tableID == table.id else { return }
            window?.makeFirstResponder(self)
            rowDrag = RowDrag(tableID: table.id, anchor: row, end: row, additive: additive)
            needsDisplay = true
            return
        }
        guard let anchor = map?.caret(at: pixels(at: start), nearest: false) else {
            if event.modifierFlags.contains(.command), !highlights.isEmpty { unmappedAddition() }
            return
        }
        beginTextInteraction()
        window?.makeFirstResponder(self)
        drag = Drag(start: start, anchor: anchor, appending: event.modifierFlags.contains(.command))
    }

    override func mouseDragged(with event: NSEvent) {
        if drag != nil || rowDrag != nil { autoscroll(with: event) }
        updateDrag(with: event)
    }

    private func updateDrag(with event: NSEvent) {
        if let rowDrag, let table = rowSelection?.tables.first(where: { $0.id == rowDrag.tableID }) {
            let y = pixels(at: convert(event.locationInWindow, from: nil)).y
            if let row = nearestRow(in: table, to: y), row != rowDrag.end {
                self.rowDrag?.end = row
                needsDisplay = true
            }
            return
        }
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
        if let rowDrag {
            cancelGesture()
            rowSelection?.commit(rowDrag.tableID, rowDrag.range, rowDrag.additive)
            return
        }
        guard let current = drag else { return }
        cancelGesture()
        let selected = current.moved ? current.span : map?.word(at: pixels(at: current.start))
        if let selected { commitFragment(selected, current.appending) }
    }

    func cancelGesture() {
        drag = nil
        rowDrag = nil
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if window?.firstResponder === self, hasCopyTarget,
           modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyFragments()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func copy(_ sender: Any?) {
        if hasCopyTarget { copyFragments() }
    }

    private var hasCopyTarget: Bool {
        if let rowSelection { return !rowSelection.rows.isEmpty }
        return !highlights.isEmpty
    }

    private func nearestRow(in table: DocumentTable, to y: CGFloat) -> Int? {
        if let row = table.rowBounds.firstIndex(where: { $0.minY <= y && y < $0.maxY }) { return row }
        return y < table.bounds.midY ? table.rowBounds.indices.first : table.rowBounds.indices.last
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard hasCopyTarget else { return nil }
        let menu = NSMenu()
        if let highlight = highlight(at: convert(event.locationInWindow, from: nil)) {
            let remove = menu.addItem(withTitle: "Remove Fragment", action: #selector(removeTarget(_:)), keyEquivalent: "")
            remove.representedObject = highlight.id
            remove.target = self
        }
        let item = menu.addItem(withTitle: rowSelection == nil ? "Copy Selection" : "Copy Table",
                                action: #selector(copy(_:)), keyEquivalent: "")
        item.target = self
        return menu
    }

    @objc private func removeTarget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        _ = removeIfPresent(id)
    }

    private func removeIfPresent(_ id: UUID) -> Bool {
        guard highlights.contains(where: { $0.id == id }) else { return false }
        removeFragment(id)
        return true
    }

    func removalActions() -> [NSAccessibilityCustomAction] {
        highlights.enumerated().map { index, highlight in
            let name = String(localized: "Remove fragment \(index + 1), \(highlight.span.text.prefix(45))")
            return NSAccessibilityCustomAction(name: name) { [weak self, id = highlight.id] in
                self?.removeIfPresent(id) ?? false
            }
        }
    }

    // One screen point expressed in the magnified document's coordinates.
    private var unit: CGFloat { 1 / max(0.0001, convert(CGSize(width: 1, height: 1), to: nil).width) }

    private func region(for box: CGRect, image: CGRect) -> CGRect {
        let scale = image.width / sourceSize.width
        return CGRect(x: image.minX + box.minX * scale, y: image.minY + box.minY * scale,
                      width: box.width * scale, height: box.height * scale)
    }

    private func highlight(at point: CGPoint) -> FragmentHighlight? {
        let image = imageRect
        guard !image.isEmpty else { return nil }
        let unit = self.unit
        // Badges are drawn last. When targets overlap, use the frontmost one.
        for index in highlights.indices.reversed() {
            if let first = highlights[index].span.boxes.first,
               badgeRect(index + 1, beside: region(for: first, image: image), unit: unit).contains(point) {
                return highlights[index]
            }
        }
        let pixel = pixels(at: point)
        return highlights.last { $0.span.boxes.contains { $0.contains(pixel) } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = imageRect
        guard !rect.isEmpty else { return }
        if let rowSelection {
            drawRows(rowSelection, image: rect)
            return
        }
        let unit = self.unit
        var visible = highlights.map(\.span)
        if let current = drag, current.moved {
            if !current.appending { visible.removeAll() }
            if let preview = current.span { visible.append(preview) }
        }
        for span in visible {
            for box in span.boxes {
                let region = region(for: box, image: rect)
                let outline = NSBezierPath(roundedRect: region, xRadius: 2 * unit, yRadius: 2 * unit)
                outline.lineWidth = unit
                NSColor.selectedTextBackgroundColor.withAlphaComponent(0.45).setFill()
                outline.fill()
                NSColor.controlAccentColor.setStroke()
                outline.stroke()
            }
        }
        for (index, span) in visible.enumerated() {
            if let first = span.boxes.first {
                drawNumber(index + 1, beside: region(for: first, image: rect), unit: unit)
            }
        }
    }

    private func drawRows(_ selection: CanvasRowSelection, image: CGRect) {
        for table in selection.tables {
            let outline = NSBezierPath(rect: region(for: table.bounds, image: image))
            outline.lineWidth = unit
            NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
            outline.stroke()
            var rows = table.id == selection.tableID ? IndexSet(selection.rows) : []
            if let rowDrag {
                if !rowDrag.additive || rowDrag.tableID != selection.tableID { rows = [] }
                if table.id == rowDrag.tableID { rows.insert(integersIn: rowDrag.range) }
            }
            for range in rows.rangeView {
                let selected = range.clamped(to: table.rowBounds.indices)
                guard !selected.isEmpty else { continue }
                let bounds = table.rowBounds[selected].reduce(CGRect.null) { $0.union($1) }
                let shape = NSBezierPath(rect: region(for: bounds, image: image))
                shape.lineWidth = 2 * unit
                NSColor.controlAccentColor.withAlphaComponent(0.2).setFill()
                shape.fill()
                NSColor.controlAccentColor.setStroke()
                shape.stroke()
            }
        }
    }

    private func badgeRect(_ number: Int, beside region: CGRect, unit: CGFloat) -> CGRect {
        let height = 16 * unit
        let width = max(height, CGFloat(8 + 7 * String(number).count) * unit)
        return CGRect(x: max(bounds.minX, region.minX - width - 2 * unit),
                      y: min(max(bounds.minY, region.midY - height / 2), max(bounds.minY, bounds.maxY - height)),
                      width: width, height: height)
    }

    private func drawNumber(_ number: Int, beside region: CGRect, unit: CGFloat) {
        let badge = badgeRect(number, beside: region, unit: unit)
        let outline = NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2)
        NSColor.systemBlue.setFill()
        outline.fill()
        let label = String(number) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10 * unit, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let textSize = label.size(withAttributes: attributes)
        label.draw(at: CGPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2),
                   withAttributes: attributes)
    }
}
