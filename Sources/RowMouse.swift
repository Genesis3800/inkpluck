import AppKit
import SwiftUI

/// The mouse on one row: clicks, right-clicks, pointing and dragging. It lies under the row's label, which lets the mouse
/// through, and the row's own buttons lie above it.
struct RowMouse: NSViewRepresentable {
    let id: UUID
    let mouse: ListMouse
    /// The space the row's own buttons take at its right edge.
    let buttonsWidth: CGFloat

    func makeNSView(context: Context) -> RowMouseView {
        let view = RowMouseView(id: id, mouse: mouse)
        mouse.rows.add(view)
        return view
    }

    func updateNSView(_ view: RowMouseView, context: Context) {
        view.id = id
        view.buttonsWidth = buttonsWidth
        view.colorScheme = context.environment.colorScheme
    }
}

final class RowMouseView: NSView {
    var id: UUID
    var buttonsWidth: CGFloat = 0
    var colorScheme = ColorScheme.light
    let mouse: ListMouse
    private var pressed: NSPoint?
    private var isDragging = false

    init(id: UUID, mouse: ListMouse) {
        self.id = id
        self.mouse = mouse
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A click counts even when the window isn't in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { point(event) }
    override func mouseMoved(with event: NSEvent) { point(event) }
    override func mouseExited(with event: NSEvent) { mouse.left(id) }

    private func point(_ event: NSEvent) {
        guard let window, let content = window.contentView else { return }
        let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        let inButtons = convert(event.locationInWindow, from: nil).x > bounds.maxX - buttonsWidth
        let place = window.convertPoint(toScreen: event.locationInWindow)
        if hit === self {
            mouse.moved(to: place, at: event.timestamp, on: id)
        } else if inButtons, mouse.hovered == id {
            mouse.reachedButtons(at: place, time: event.timestamp)
        } else {
            // The search bar or the Undo line covers the row here.
            mouse.left(id)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
        pressed = event.locationInWindow
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed, !isDragging else { return }
        let place = event.locationInWindow
        guard hypot(place.x - pressed.x, place.y - pressed.y) > ListMouse.dragDistance else { return }
        isDragging = true
        mouse.pickUp(self, event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard pressed != nil, !isDragging, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        mouse.model.click(id)
    }

    /// The button is still down, so an item that took a moment to prepare can still be picked up.
    var isPressed: Bool { pressed != nil }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item = mouse.model.item(id) else { return nil }
        mouse.model.stopPointing()
        let menu = NSMenu()
        for (index, group) in RowAction.groups(for: item, in: mouse.model).enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            group.forEach { menu.addItem(RowMenuItem($0)) }
        }
        return menu
    }
}

private final class RowMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ action: RowAction) {
        run = action.run
        super.init(title: action.name, action: #selector(choose), keyEquivalent: action.key)
        keyEquivalentModifierMask = action.modifiers
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func choose() { run() }
}

/// What the rows share about the mouse: the row under the pointer, the pointer's way to the side pane, and the item being
/// dragged.
@MainActor
@Observable
final class ListMouse {
    /// Less movement than this is a click.
    static let dragDistance: CGFloat = 4
    /// How long the pointer has to stop on its way to the side pane before the row it stopped on counts.
    private static let stopTime = Duration.milliseconds(250)

    @ObservationIgnored let model: ClipboardModel
    @ObservationIgnored var paneEdge = HorizontalEdge.trailing
    @ObservationIgnored let rows = NSHashTable<RowMouseView>.weakObjects()
    /// Checks replace this, as a real drag takes over the Mac's pointer.
    @ObservationIgnored var beginDrag: (RowMouseView, [NSDraggingItem], NSEvent, ItemDrag) -> Void = {
        $0.beginDraggingSession(with: $1, event: $2, source: $3)
    }
    @ObservationIgnored var windowDrag = WindowDrag()
    /// The drag under way. AppKit doesn't keep its source.
    @ObservationIgnored var drag: ItemDrag?
    @ObservationIgnored private var trail = PointerTrail()
    /// The row the model was last told about.
    @ObservationIgnored private var pointed: UUID?
    @ObservationIgnored private var stopping: Task<Void, Never>?

    private(set) var hovered: UUID?
    /// Where a dragged pin would go.
    var pinGap: PinGap?

    init(_ model: ClipboardModel) { self.model = model }

    // MARK: Pointing

    /// The pointer is on a row. Rows also move under a resting pointer, which doesn't count as pointing.
    func moved(to point: NSPoint, at time: TimeInterval, on id: UUID) {
        hovered = id
        guard trail.add(point, at: time) else { return }
        model.pointerDidMove()
        stopping?.cancel()
        if model.shown != nil, trail.isHeading(to: paneEdge) {
            model.point(at: id, headingToPane: true)
            pointed = nil
            stopping = Task { [weak self] in
                try? await Task.sleep(for: Self.stopTime)
                guard !Task.isCancelled, let self, hovered == id else { return }
                pointed = id
                model.point(at: id)
            }
        } else if pointed != id {
            pointed = id
            model.point(at: id)
        }
    }

    func reachedButtons(at point: NSPoint, time: TimeInterval) {
        _ = trail.add(point, at: time)
        forgetRow()
        model.stopPointing()
    }

    func left(_ id: UUID) {
        guard hovered == id else { return }
        hovered = nil
        forgetRow()
        model.stopPointing()
    }

    func scrolled() {
        hovered = nil
        forgetRow()
        model.listScrolled()
    }

    /// The window opened or closed, or the arrow keys took over. Where the pointer was no longer counts.
    func reset() {
        hovered = nil
        forgetRow()
        trail = PointerTrail()
    }

    private func forgetRow() {
        stopping?.cancel()
        pointed = nil
    }

    // MARK: Dragging

    /// Lifts a row's item. A picture first has to be written to a file, and the button may be up again by then.
    func pickUp(_ view: RowMouseView, _ event: NSEvent) {
        guard let item = model.item(view.id) else { return }
        Task {
            let contents = await DragContents(item, in: model)
            guard view.isPressed, let window = view.window, !contents.writers.isEmpty else { return }
            let items = contents.writers.map(NSDraggingItem.init)
            let card = DragCard.image(of: item, colorScheme: view.colorScheme, scale: window.backingScaleFactor) ?? NSImage()
            let grabbed = view.convert(event.locationInWindow, from: nil)
            // The card leaves from its row, but never further from the pointer than its own width.
            let origin = NSPoint(x: max(-DragCard.margin, grabbed.x - card.size.width + DragCard.margin * 2),
                                 y: view.bounds.midY - card.size.height / 2)
            for (index, part) in items.enumerated() {
                part.setDraggingFrame(NSRect(origin: origin, size: card.size), contents: index == 0 ? card : nil)
            }
            let drag = ItemDrag(item, files: contents.files, mouse: self, window: window)
            self.drag = drag
            // First, as the window may move when the pane closes.
            beginDrag(view, items, event, drag)
            model.dragStarted()
        }
    }

    /// The gap between pins nearest to a point on the screen, or nil away from the pins and where the pin already is.
    func gap(for id: UUID, at point: NSPoint) -> PinGap? {
        guard !model.isSearching else { return nil }
        let places = model.visiblePins.compactMap { pin in
            // SwiftUI keeps some rows that are gone, hidden, for later.
            rows.allObjects.first { $0.id == pin.id && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
                .map { (id: pin.id, frame: $0.screenFrame) }
        }
        guard let first = places.first, let last = places.last, let index = places.firstIndex(where: { $0.id == id }),
              point.y < first.frame.maxY + PanelMetrics.rowHeight,
              point.y > last.frame.minY - PanelMetrics.rowHeight else { return nil }
        let target = places.firstIndex { point.y > $0.frame.midY } ?? places.count
        guard target != index, target != index + 1 else { return nil }
        if target < places.count { return PinGap(row: places[target].id, isBelow: false, above: places[target].id) }
        // Pins that aren't on view stay below.
        let pins = model.pinnedItems.map(\.id)
        let next = pins.firstIndex(of: last.id).map { $0 + 1 } ?? pins.count
        return PinGap(row: last.id, isBelow: true, above: next < pins.count ? pins[next] : nil)
    }
}

extension RowMouseView {
    fileprivate var screenFrame: NSRect { window?.convertToScreen(convert(bounds, to: nil)) ?? .zero }
}

/// A place for a dragged pin: the row that shows the line, and the pin it would go above, or nil for the end.
struct PinGap: Equatable {
    let row: UUID
    let isBelow: Bool
    let above: UUID?
}

/// Where the pointer has been in the last moments, to tell whether it is on its way to the side pane.
struct PointerTrail {
    private static let memory: TimeInterval = 0.12
    private var points: [(place: NSPoint, time: TimeInterval)] = []

    /// Returns whether the pointer really moved. It isn't known for the first point.
    mutating func add(_ place: NSPoint, at time: TimeInterval) -> Bool {
        let last = points.last?.place
        guard place != last else { return false }
        points.append((place, time))
        points.removeAll { time - $0.time > Self.memory }
        return last != nil
    }

    /// Mostly sideways, and towards the pane.
    func isHeading(to edge: HorizontalEdge) -> Bool {
        guard let first = points.first?.place, let last = points.last?.place else { return false }
        let across = edge == .trailing ? last.x - first.x : first.x - last.x
        return across > 2 && across > abs(last.y - first.y)
    }
}
