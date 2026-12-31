import AppKit
import SwiftUI

struct FragmentHighlight: Equatable {
    let id: UUID
    let span: FragmentSpan
}

/// A drag across cells selects them and one inside a cell or beside the table selects words, whichever was on before.
struct CanvasCellSelection {
    let tables: [DocumentTable]
    let tableID: String?
    let rows: Set<Int>
    let columns: ClosedRange<Int>?
    /// Cells are selected now, rather than words.
    let isActive: Bool
    let commit: (String, ClosedRange<Int>, ClosedRange<Int>, Bool) -> Void
    let resize: (String, ClosedRange<Int>, ClosedRange<Int>, ClosedRange<Int>) -> Void
    /// The cells of each table that show something the reader found no text in.
    var unread: [String: Set<TableCell>] = [:]
}

/// The keyboard in the picture or its transcript, which the clipboard window moves there with Tab.
struct CanvasKeyboard {
    let isHere: Bool
    /// The picture got or lost the keyboard. The second value says whether it shows where the arrow keys are: not after a click.
    let changed: (Bool, Bool) -> Void
    /// Return, Esc and Tab, which the window decides about.
    let press: (ClipboardModel.Key) -> Bool

    /// Gives a view the keyboard, or takes it away, when the window has decided so.
    @MainActor func move(to view: NSView) {
        guard let window = view.window, isHere != (window.firstResponder === view) else { return }
        window.makeFirstResponder(isHere ? view : nil)
    }
}

/// Draws and hit-tests precise character selections in source-image coordinates.
@MainActor
final class FragmentSelectionView: NSView {
    var map: FragmentMap? {
        // Within one picture the map only ever arrives.
        didSet { if (map == nil) != (oldValue == nil) { forgetWords() } }
    }
    var sourceSize = CGSize.zero
    weak var linkButtons: LinkButtonsView?
    var highlights: [FragmentHighlight] = [] {
        didSet {
            if highlights.isEmpty { wordPlace?.anchor = nil }
            needsDisplay = true
            linkButtons?.refresh()
        }
    }
    var unmappedAddition: () -> Void = {}
    var unlocatedText: () -> Void = {}
    var beginTextInteraction: () -> Void = {}
    var commitFragment: (FragmentSpan, Bool) -> Void = { _, _ in }
    var removeFragment: (UUID) -> Void = { _ in }
    var removeNewestSelection: () -> Bool = { false }
    var restoreRemovedSelection: () -> Bool = { false }
    var copyFragments: () -> Void = {}
    /// Called when the screenshot gains or loses keyboard focus.
    var focusChanged: (Bool) -> Void = { _ in }
    /// Nil once the picture has left the window.
    var keyboard: CanvasKeyboard?
    /// Where a search's words are, in image pixels.
    var matches: [CGRect] = [] { didSet { if matches != oldValue { needsDisplay = true } } }
    /// Tells VoiceOver what Delete and ⌘Z did, as the footer doesn't change.
    var announce: (String) -> Void = { FragmentSelectionView.postAnnouncement($0) }
    var cellSelection: CanvasCellSelection? {
        didSet {
            // The cells that weren't read are found after the reading arrives.
            if oldValue?.unread != cellSelection?.unread { needsDisplay = true }
            // Cancel a drag if its starting selection was replaced.
            guard oldValue?.tableID != cellSelection?.tableID || oldValue?.rows != cellSelection?.rows
                    || oldValue?.columns != cellSelection?.columns || oldValue?.isActive != cellSelection?.isActive else { return }
            cellDrag = nil
            if oldValue?.tableID != cellSelection?.tableID { cellPlace = nil }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    private struct Drag {
        let start: CGPoint
        let anchor: Int
        let appending: Bool
        var moved = false
        var lastEnd: Int?
        var span: FragmentSpan?
        /// In image pixels. Links react to these even where the letters can't be selected.
        var extent: [CGRect] = []
        var pointer = CGPoint.zero
    }
    private var drag: Drag?
    typealias Cell = (row: Int, column: Int)
    private struct Handle {
        let rows: ClosedRange<Int>
        let fixed: Cell
        let moving: Cell
        let center: CGPoint
        let top: Bool
        let left: Bool
    }
    private enum CellOperation {
        case replace, add, resize(Handle)
    }
    private struct CellDrag {
        let tableID: String
        let start: CGPoint
        let anchor: Cell
        var end: Cell
        let operation: CellOperation
        var rows: ClosedRange<Int> { min(anchor.row, end.row)...max(anchor.row, end.row) }
        var columns: ClosedRange<Int> { min(anchor.column, end.column)...max(anchor.column, end.column) }
    }
    private var cellDrag: CellDrag?

    /// Where the arrow keys are. A word is an index into `words`.
    var wordPlace: Place<Int>?
    var cellPlace: Place<Cell>?
    private var showsPlace = false { didSet { if showsPlace != oldValue { needsDisplay = true } } }
    var words: [FragmentSpan] { wordElements.map(\.span) }
    /// Made when a key or VoiceOver first needs them.
    private var wordElements: [WordElement] {
        if let madeElements { return madeElements }
        let elements = (map?.words ?? []).map { WordElement($0, in: self) }
        madeElements = elements
        return elements
    }
    private var madeElements: [WordElement]?

    /// The words belong to one picture and one reading of it.
    func forgetWords() {
        forgetPlace()
        madeElements = nil
    }

    /// The ring around what is on view of the picture follows it.
    func viewportChanged() { if showsPlace { needsDisplay = true } }

    private func forgetPlace() {
        wordPlace = nil
        cellPlace = nil
    }

    var isSelectingCells: Bool { cellSelection?.isActive == true }
    /// Whether the drag selects cells. One that may still select words does so until it reaches another cell.
    private var dragSelectsCells: Bool {
        guard let cellDrag else { return false }
        guard case .replace = cellDrag.operation, cellDrag.end == cellDrag.anchor else { return true }
        return isSelectingCells && drag?.span == nil
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The NSImageView scales its centered image proportionally; OCR coordinates are bitmap pixels.
    var imageRect: CGRect {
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
        // Handles and numbered badges can extend into the letterbox.
        return imageRect.contains(local) || handle(at: local) != nil || highlight(at: local) != nil ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        // A click anywhere on the screenshot gives it the keyboard, for Delete, ⌘Z and pinching.
        takeFocusFromClick()
        let adding = event.modifierFlags.contains(.command)
        if beginCellDrag(at: start, adding: adding) { return }
        // A click away from the text only gives the screenshot keyboard focus.
        guard imageRect.contains(start) else { return }
        guard let anchor = map?.caret(at: pixels(at: start), nearest: false) else {
            if adding, !highlights.isEmpty { unmappedAddition() }
            return
        }
        beginTextInteraction()
        drag = Drag(start: start, anchor: anchor, appending: adding)
    }

    /// Returns false if the drag can select words, perhaps as well as cells.
    private func beginCellDrag(at start: CGPoint, adding: Bool) -> Bool {
        guard let selection = cellSelection, !imageRect.isEmpty else { return false }
        needsDisplay = true
        if !adding, let handle = handle(at: start), let id = selection.tableID {
            cellDrag = CellDrag(tableID: id, start: start, anchor: handle.fixed, end: handle.moving, operation: .resize(handle))
            return true
        }
        let point = pixels(at: start)
        let table = selection.tables.first { $0.bounds.contains(point) }
        // What is added to selected words is words too.
        if let table, isSelectingCells || !adding || highlights.isEmpty {
            let cell = table.cell(at: point)
            cellDrag = CellDrag(tableID: table.id, start: start, anchor: cell, end: cell, operation: adding && isSelectingCells ? .add : .replace)
        }
        return cellDrag != nil && adding && isSelectingCells
    }

    override func rightMouseDown(with event: NSEvent) {
        // A right-click is a click on the screenshot too, so ⌘Z after Remove This Piece comes here.
        takeFocusFromClick()
        super.rightMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if drag != nil || cellDrag != nil { autoscroll(with: event) }
        updateDrag(with: event)
    }

    private func updateDrag(with event: NSEvent) {
        updateCellDrag(with: event)
        updateTextDrag(with: event)
    }

    private func updateCellDrag(with event: NSEvent) {
        if let cellDrag, let table = cellSelection?.tables.first(where: { $0.id == cellDrag.tableID }) {
            let point = convert(event.locationInWindow, from: nil)
            var cell: Cell
            if case .resize(let handle) = cellDrag.operation {
                // A handle straddles two grid lines. Preserve its grab offset and keep
                // the untouched axis stable for a horizontal or vertical resize.
                let dx = point.x - cellDrag.start.x, dy = point.y - cellDrag.start.y
                var pixel = pixels(at: CGPoint(x: handle.center.x + dx, y: handle.center.y + dy))
                if !handle.left { pixel.x -= 0.00001 }
                if !handle.top { pixel.y -= 0.00001 }
                cell = table.cell(at: pixel)
                if abs(dx) < 2 * unit { cell.column = handle.moving.column }
                if abs(dy) < 2 * unit { cell.row = handle.moving.row }
            } else {
                cell = table.cell(at: pixels(at: point))
            }
            if cell != cellDrag.end {
                self.cellDrag?.end = cell
                needsDisplay = true
            }
        }
    }

    private func updateTextDrag(with event: NSEvent) {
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
        current.pointer = pixels(at: point)
        if let end, end != current.lastEnd {
            current.lastEnd = end
            let range = min(current.anchor, end)..<max(current.anchor, end)
            current.span = map.span(in: range)
            current.extent = map.extent(of: range)
        }
        drag = current
        needsDisplay = true
        linkButtons?.refresh()
    }

    override func mouseUp(with event: NSEvent) {
        updateDrag(with: event)
        if dragSelectsCells, let cellDrag {
            cancelGesture()
            switch cellDrag.operation {
            case .resize(let handle): cellSelection?.resize(cellDrag.tableID, handle.rows, cellDrag.rows, cellDrag.columns)
            case .add: cellSelection?.commit(cellDrag.tableID, cellDrag.rows, cellDrag.columns, true)
            case .replace: cellSelection?.commit(cellDrag.tableID, cellDrag.rows, cellDrag.columns, false)
            }
            return
        }
        let current = drag
        cancelGesture()
        guard let current else { return }
        let selected = current.moved ? current.span : map?.word(at: pixels(at: current.start))
        if let selected {
            commitFragment(selected, current.appending)
        } else if current.moved, let end = current.lastEnd,
                  map?.hasUnlocatedText(in: min(current.anchor, end)..<max(current.anchor, end)) == true {
            unlocatedText()
        }
    }

    func cancelGesture() {
        drag = nil
        cellDrag = nil
        needsDisplay = true
        linkButtons?.refresh()
    }

    /// Whether the selection reaches any letter of a link. A drag counts as soon as it gets there.
    func covers(_ link: ImageLink) -> Bool {
        if let drag, drag.moved {
            if link.bounds.contains(drag.pointer) || drag.extent.contains(where: link.isTouched) { return true }
            if !drag.appending { return false } // It replaces the selection.
        }
        return highlights.contains { $0.span.boxes.contains(where: link.isTouched) }
    }

    override func cancelOperation(_ sender: Any?) {
        // NSView doesn't implement cancelOperation(_:) itself, so pass it along the responder chain instead of to super.
        if cellDrag != nil || drag != nil { cancelGesture() }
        else { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, cellDrag != nil || drag != nil {
            cancelGesture()
            return
        }
        // Delete and forward Delete remove the newest selection, but not during a drag. They never sound the alert.
        if event.keyCode == 51 || event.keyCode == 117, event.modifierFlags.isDisjoint(with: [.command, .option, .control]) {
            if cellDrag == nil, drag == nil, removeNewestSelection() { announce("Selection removed") }
            return
        }
        if let keyboard, press(event, in: keyboard) { return }
        super.keyDown(with: event)
    }

    /// A click anywhere in the screenshot area gives it the keyboard, and asks the menu bar panel to make Inkpluck active:
    /// macOS sends trackpad pinches only to the active app.
    func takeFocusFromClick() {
        window?.makeFirstResponder(self)
        forgetPlace()
        if showsPlace {
            showsPlace = false
            keyboard?.changed(true, false)
        }
        NotificationCenter.default.post(name: PanelActivation.screenshotClicked, object: window)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyboard?.move(to: self)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            showsPlace = keyboard != nil
            focusChanged(true)
            keyboard?.changed(true, true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            cancelGesture()
            showsPlace = false
            focusChanged(false)
            keyboard?.changed(false, false)
        }
        return accepted
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if window?.firstResponder === self, hasCopyTarget,
           modifiers == .command, event.characters?.lowercased() == "c" {
            copyFragments()
            return true
        }
        // ⌘Z on the screenshot puts back the last removed selection.
        if window?.firstResponder === self, cellDrag == nil, drag == nil,
           modifiers == .command, event.characters?.lowercased() == "z", restoreRemovedSelection() {
            announce("Selection restored")
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private static func postAnnouncement(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    @objc func copy(_ sender: Any?) {
        if hasCopyTarget { copyFragments() }
    }

    var hasCopyTarget: Bool {
        if isSelectingCells { return cellSelection?.rows.isEmpty == false }
        return !highlights.isEmpty
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let linkItems = linkButtons?.menuItems(for: event) ?? []
        linkItems.forEach(menu.addItem)
        guard hasCopyTarget else { return linkItems.isEmpty ? nil : menu }
        if !linkItems.isEmpty { menu.addItem(.separator()) }
        if let highlight = highlight(at: convert(event.locationInWindow, from: nil)) {
            let remove = menu.addItem(withTitle: "Remove This Piece", action: #selector(removeTarget(_:)), keyEquivalent: "")
            remove.representedObject = highlight.id
            remove.target = self
        }
        let item = menu.addItem(withTitle: isSelectingCells ? "Copy Table" : "Copy Selection",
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
            let name = String(localized: "Remove piece \(index + 1), \(highlight.span.text.prefix(45))")
            return NSAccessibilityCustomAction(name: name) { [weak self, id = highlight.id] in
                self?.removeIfPresent(id) ?? false
            }
        }
    }

    override func isAccessibilityElement() -> Bool { map?.isEmpty == false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Text in the picture" }
    override func accessibilityChildren() -> [Any]? { wordElements }

    // One screen point expressed in the magnified document's coordinates.
    var unit: CGFloat { 1 / max(0.0001, convert(CGSize(width: 1, height: 1), to: nil).width) }

    func region(for box: CGRect, image: CGRect) -> CGRect {
        let scale = image.width / sourceSize.width
        return CGRect(x: image.minX + box.minX * scale, y: image.minY + box.minY * scale,
                      width: box.width * scale, height: box.height * scale)
    }

    private func highlight(at point: CGPoint) -> FragmentHighlight? {
        let image = imageRect
        guard !image.isEmpty else { return nil }
        let unit = self.unit
        // Badges are drawn last. When targets overlap, use the frontmost one.
        for index in highlights.indices.reversed() where highlights.count > 1 {
            if let first = highlights[index].span.boxes.first,
               badgeRect(index + 1, beside: region(for: first, image: image), unit: unit).contains(point) {
                return highlights[index]
            }
        }
        let pixel = pixels(at: point)
        return highlights.last { $0.span.boxes.contains { $0.contains(pixel) } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let image = imageRect
        guard !image.isEmpty else { return }
        drawMarks(matches.map { region(for: $0, image: image) }, line: Glass.searchMark, fill: Glass.searchMarkFill, width: 2)
        if let cellSelection, dragSelectsCells || (isSelectingCells && drag?.moved != true) {
            drawCells(cellSelection, image: image)
        } else {
            drawWords(image: image)
        }
        if showsPlace { drawPlace(image: image) }
    }

    /// A thicker line where the arrow keys are, or around what is on view of the picture until one of them is pressed.
    private func drawPlace(image: CGRect) {
        let boxes = placeBoxes
        let regions = boxes.isEmpty ? [image.intersection(visibleRect).insetBy(dx: 3.5 * unit, dy: 3.5 * unit)]
                                    : boxes.map { region(for: $0, image: image) }
        drawMarks(regions, line: Glass.mark, fill: nil, width: 2.5)
    }

    private func drawWords(image: CGRect) {
        var visible = highlights.map(\.span)
        if let current = drag, current.moved {
            if !current.appending { visible.removeAll() }
            if let preview = current.span { visible.append(preview) }
        }
        drawMarks(visible.flatMap(\.boxes).map { region(for: $0, image: image) }, line: Glass.mark, fill: Glass.markFill, width: 1.5)
        guard visible.count > 1 else { return }
        for (index, span) in visible.enumerated() {
            if let first = span.boxes.first { drawNumber(index + 1, beside: region(for: first, image: image)) }
        }
    }

    /// Fills each region and draws a line around it, with a thin white edge outside the line so it shows on any picture.
    private func drawMarks(_ regions: [CGRect], line: Color, fill: Color?, width: CGFloat) {
        let unit = self.unit
        func outline(_ region: CGRect, _ distance: CGFloat) -> NSBezierPath {
            NSBezierPath(roundedRect: region.insetBy(dx: -distance * unit, dy: -distance * unit), xRadius: 3 * unit, yRadius: 3 * unit)
        }
        NSColor.white.withAlphaComponent(0.9).setStroke()
        for region in regions {
            let edge = outline(region, width + 0.5)
            edge.lineWidth = unit
            edge.stroke()
        }
        NSColor(line).setStroke()
        for region in regions {
            if let fill {
                NSColor(fill).setFill()
                outline(region, 0).fill()
            }
            let mark = outline(region, width / 2)
            mark.lineWidth = width * unit
            mark.stroke()
        }
    }

    private func drawCells(_ selection: CanvasCellSelection, image: CGRect) {
        let unit = self.unit
        for table in selection.tables {
            var rows = table.id == selection.tableID ? IndexSet(selection.rows.filter(table.rows.indices.contains)) : []
            var columns = selection.columns
            if let gesture = cellDrag {
                switch gesture.operation {
                case .replace: rows = []
                case .resize(let handle): rows.remove(integersIn: handle.rows)
                case .add: break
                }
                if table.id == gesture.tableID {
                    let mismatch: Bool
                    if case .add = gesture.operation, !selection.rows.isEmpty {
                        mismatch = gesture.columns != columns || table.id != selection.tableID
                    } else {
                        mismatch = false
                    }
                    if mismatch {
                        // Show where the pointer is without suggesting an incompatible range will be copied.
                        let candidate = NSBezierPath(rect: region(for: table.bounds(rows: gesture.rows, columns: gesture.columns), image: image))
                        candidate.lineWidth = 1.5 * unit
                        candidate.setLineDash([4 * unit, 3 * unit], count: 2, phase: 0)
                        NSColor.secondaryLabelColor.setStroke()
                        candidate.stroke()
                    } else {
                        rows.insert(integersIn: gesture.rows)
                        columns = gesture.columns
                    }
                }
            } else if selection.rows.isEmpty {
                // Nothing is selected yet, so show where the tables are.
                let outline = NSBezierPath(rect: region(for: table.bounds, image: image))
                outline.lineWidth = unit
                NSColor(Glass.mark).withAlphaComponent(0.5).setStroke()
                outline.stroke()
            }
            guard let columns else { continue }
            drawMarks(rows.rangeView.map { region(for: table.bounds(rows: ClosedRange($0), columns: columns), image: image) },
                      line: Glass.mark, fill: Glass.markFill, width: 2)
        }
        drawUnread(selection, image: image)
        if cellDrag == nil {
            for handle in selectionHandles() {
                let dot = NSBezierPath(ovalIn: square(at: handle.center, width: 7 * unit))
                NSColor(Glass.mark).setFill()
                dot.fill()
                NSColor.white.setStroke()
                dot.lineWidth = unit
                dot.stroke()
            }
        }
    }

    /// A dashed line inside each cell that shows something the reader found no text in, so that its text can be typed.
    private func drawUnread(_ selection: CanvasCellSelection, image: CGRect) {
        let unit = self.unit
        for table in selection.tables {
            for cell in selection.unread[table.id] ?? [] {
                let box = table.bounds(rows: cell.row...cell.row, columns: cell.column...cell.column)
                guard !box.isNull else { continue }
                let place = region(for: box, image: image).insetBy(dx: 3 * unit, dy: 3 * unit)
                guard place.width > 0, place.height > 0 else { continue }
                let mark = NSBezierPath(roundedRect: place, xRadius: 3 * unit, yRadius: 3 * unit)
                mark.setLineDash([4 * unit, 3 * unit], count: 2, phase: 0)
                // A thin white edge, so the line shows on any picture.
                mark.lineWidth = 2.5 * unit
                NSColor.white.withAlphaComponent(0.9).setStroke()
                mark.stroke()
                mark.lineWidth = 1.5 * unit
                NSColor(Glass.mark).setStroke()
                mark.stroke()
            }
        }
    }

    private func selectionHandles() -> [Handle] {
        guard isSelectingCells, let selection = cellSelection, let columns = selection.columns, !selection.rows.isEmpty,
              !imageRect.isEmpty, let table = selection.tables.first(where: { $0.id == selection.tableID }) else { return [] }
        let image = imageRect
        let selected = IndexSet(selection.rows.filter(table.rows.indices.contains))
        var handles: [Handle] = []
        for range in selected.rangeView {
            let rows = ClosedRange(range)
            let rect = region(for: table.bounds(rows: rows, columns: columns), image: image)
            for top in [true, false] {
                for left in [true, false] {
                    let moving = (top ? rows.lowerBound : rows.upperBound, left ? columns.lowerBound : columns.upperBound)
                    let fixed = (top ? rows.upperBound : rows.lowerBound, left ? columns.upperBound : columns.lowerBound)
                    handles.append(Handle(rows: rows, fixed: fixed, moving: moving,
                                          center: CGPoint(x: left ? rect.minX : rect.maxX, y: top ? rect.minY : rect.maxY),
                                          top: top, left: left))
                }
            }
        }
        return handles
    }

    private func square(at point: CGPoint, width: CGFloat) -> CGRect {
        CGRect(x: point.x - width / 2, y: point.y - width / 2, width: width, height: width)
    }

    private func handle(at point: CGPoint) -> Handle? {
        // In a fitted large screenshot multiple targets can touch. Prefer the nearest visible corner.
        let radius = 6 * unit
        return selectionHandles().compactMap { handle -> (Handle, CGFloat)? in
            let distance = hypot(handle.center.x - point.x, handle.center.y - point.y)
            return distance <= radius ? (handle, distance) : nil
        }.min { $0.1 < $1.1 }?.0
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard isSelectingCells, let selection = cellSelection, !imageRect.isEmpty else { return }
        for table in selection.tables {
            addCursorRect(region(for: table.bounds, image: imageRect), cursor: .crosshair)
        }
        for handle in selectionHandles() {
            let position: NSCursor.FrameResizePosition = handle.top
                ? (handle.left ? .topLeft : .topRight)
                : (handle.left ? .bottomLeft : .bottomRight)
            addCursorRect(square(at: handle.center, width: 12 * unit), cursor: .frameResize(position: position, directions: .all))
        }
    }

    private func badgeRect(_ number: Int, beside region: CGRect, unit: CGFloat) -> CGRect {
        let height = 18 * unit
        let width = max(height, CGFloat(8 + 7 * String(number).count) * unit)
        return CGRect(x: max(bounds.minX, region.minX - width - 4 * unit),
                      y: min(max(bounds.minY, region.midY - height / 2), max(bounds.minY, bounds.maxY - height)),
                      width: width, height: height)
    }

    private func drawNumber(_ number: Int, beside region: CGRect) {
        let unit = self.unit
        let badge = badgeRect(number, beside: region, unit: unit)
        let outline = NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2)
        outline.lineWidth = 3 * unit
        NSColor.white.setStroke()
        outline.stroke()
        NSColor(Glass.mark).setFill()
        outline.fill()
        let label = String(number) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11 * unit, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let textSize = label.size(withAttributes: attributes)
        label.draw(at: CGPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2),
                   withAttributes: attributes)
    }
}
