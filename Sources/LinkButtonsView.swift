import AppKit

/// Puts a small button on the corner of each link in a screenshot. A click copies the address, and ⌘-click opens it.
/// Everywhere else, the mouse reaches the text selection underneath.
@MainActor
final class LinkButtonsView: NSView {
    /// With more links than this, buttons would hide the screenshot, so each one waits for the pointer.
    private static let crowd = 8
    /// In smaller text, a button would cover more than one line above its link, so it waits for the pointer too.
    /// This is the font size in points on screen. A full-screen capture in the panel comes to about 5.
    private static let smallestText: CGFloat = 8

    var links: [ImageLink] = [] {
        didSet { if links != oldValue { refresh() } }
    }
    var copyLink: (ImageLink) -> Bool = { _ in false }
    var openLink: (ImageLink) -> Bool = { _ in false }

    private let canvas: FragmentSelectionView
    private let label = LinkLabel()
    private var buttons: [LinkButton] = []
    /// In window coordinates, so scrolling or zooming under a still pointer can't leave it behind.
    private var pointer: CGPoint?
    private var hovered: ImageLink?
    private var isOnButton = false
    private var showsLabel = false
    /// The label of a link that was just used stays away until the pointer leaves its button.
    private var used: ImageLink?
    private var press: (link: ImageLink, event: NSEvent)?
    private var isSelectingText = false
    private var answer: (link: ImageLink, face: LinkButton.Face)?
    private var clearAnswer: Task<Void, Never>?

    init(canvas: FragmentSelectionView) {
        self.canvas = canvas
        super.init(frame: canvas.frame)
        label.isHidden = true
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    /// The links whose buttons are on screen, and where to click them.
    var visibleButtons: [(link: ImageLink, frame: CGRect)] { buttons.map { ($0.link, square(for: $0.link)) } }
    var visibleLabel: String? { label.isHidden ? nil : label.text }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }

    /// A new image starts without the previous one's buttons, press or confirmation.
    func reset() {
        clearAnswer?.cancel()
        answer = nil
        press = nil
        isSelectingText = false
        showsLabel = false
        used = nil
        links = []
    }

    // The panel can close under the pointer without an exit event. Its label must not be there when it opens again.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowLostFocus(_:)), name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func windowLostFocus(_ note: Notification) { movePointer(to: nil) }

    // MARK: Layout

    /// Update the buttons after a change to the links, the selection, the zoom or the pointer.
    func refresh() {
        (hovered, isOnButton) = underPointer
        layOutButtons()
        // A button that just appeared can be the one under the pointer.
        let now = underPointer
        guard now != (hovered, isOnButton) else { return }
        (hovered, isOnButton) = now
        layOutButtons()
    }

    private func layOutButtons() {
        let unit = canvas.unit
        if !isOnButton { showsLabel = false }
        let crowded = links.count > Self.crowd
        let shown = canvas.imageRect.isEmpty ? [] : links.filter { link in
            let always = !crowded && link.textSize * scale / unit >= Self.smallestText
            return (always || link == hovered || link == answer?.link) && !canvas.covers(link)
        }
        while buttons.count > shown.count { buttons.removeLast().removeFromSuperview() }
        while buttons.count < shown.count {
            let button = LinkButton(link: shown[buttons.count])
            buttons.append(button)
            addSubview(button, positioned: .below, relativeTo: label)
        }
        for (button, link) in zip(buttons, shown) {
            button.link = link
            button.face = answer?.link == link ? answer?.face ?? .link : .link
            button.isHovered = isOnButton && link == hovered
            button.place(square(for: link).insetBy(dx: -LinkButton.margin * unit, dy: -LinkButton.margin * unit), unit: unit)
        }
        if showsLabel, let hovered, shown.contains(hovered) {
            label.show(hovered.url, beside: square(for: hovered), text: region(for: hovered), within: visibleArea, unit: unit)
            label.isHidden = false
        } else {
            label.isHidden = true
        }
        window?.invalidateCursorRects(for: self)
    }

    /// Document units per image pixel.
    private var scale: CGFloat { canvas.imageRect.width / max(1, canvas.sourceSize.width) }

    private func region(for link: ImageLink) -> CGRect { canvas.region(for: link.bounds, image: canvas.imageRect) }

    /// The button sits just above the end of the address, at a fixed size on screen and inside the image.
    private func square(for link: ImageLink) -> CGRect {
        let image = canvas.imageRect
        let text = region(for: link)
        let unit = canvas.unit
        let side = LinkButton.side * unit
        // On a QR code it is centered on the corner.
        let overlap = link.letters.count == 1 ? side / 2 : 2 * unit
        return CGRect(x: max(image.minX, min(text.maxX - 6 * unit, image.maxX - side)),
                      y: max(image.minY, min(text.minY - side + overlap, image.maxY - side)), width: side, height: side)
    }

    /// A little larger than the button, because a near miss would select a word and replace the selection.
    /// It doesn't reach further down, where a click is meant for the address itself.
    private func target(for link: ImageLink) -> CGRect {
        let square = square(for: link)
        let reach = 3 * canvas.unit
        return CGRect(x: square.minX - reach, y: square.minY - reach, width: square.width + 2 * reach, height: square.height + reach)
    }

    /// A small screenshot can leave room around it for the label.
    private var visibleArea: CGRect {
        guard let clip = enclosingScrollView?.contentView else { return bounds }
        return convert(clip.bounds, from: clip)
    }

    // MARK: Pointer

    /// Buttons on neighboring lines can nearly touch. The margin around one must not take clicks from the other.
    private func button(at point: CGPoint) -> LinkButton? {
        buttons.last { square(for: $0.link).contains(point) } ?? buttons.last { target(for: $0.link).contains(point) }
    }

    private func linkText(at point: CGPoint) -> ImageLink? {
        let reach = 2 * canvas.unit
        return links.filter { region(for: $0).insetBy(dx: -reach, dy: -reach).contains(point) }
            .min { abs(region(for: $0).midY - point.y) < abs(region(for: $1).midY - point.y) }
    }

    /// A button on screen keeps the pointer even where it covers another link. A window that shrinks or a screenshot that
    /// scrolls can leave the pointer outside.
    private func link(under point: CGPoint) -> (ImageLink?, isOnButton: Bool) {
        guard visibleArea.contains(point) else { return (nil, false) }
        if let button = button(at: point), links.contains(button.link), !canvas.covers(button.link) { return (button.link, true) }
        guard let link = linkText(at: point), !canvas.covers(link) else { return (nil, false) }
        return (link, target(for: link).contains(point)) // Its button is about to appear.
    }

    private var underPointer: (ImageLink?, isOnButton: Bool) { pointer.map { link(under: convert($0, from: nil)) } ?? (nil, false) }

    override func mouseEntered(with event: NSEvent) { movePointer(to: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { movePointer(to: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { movePointer(to: nil) }

    private func movePointer(to location: CGPoint?) {
        pointer = location
        let (link, isOnButton) = underPointer
        if !isOnButton || link != used { used = nil }
        let showsLabel = isOnButton && used == nil
        guard link != hovered || isOnButton != self.isOnButton || showsLabel != self.showsLabel else { return }
        self.showsLabel = showsLabel
        refresh()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for button in buttons { addCursorRect(target(for: button.link), cursor: .pointingHand) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        button(at: convert(point, from: superview)) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        isSelectingText = false // An earlier drag may never have ended, for example if the panel closed under it.
        canvas.takeFocusFromClick()
        guard let button = button(at: convert(event.locationInWindow, from: nil)) else { return }
        press = (button.link, event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let press {
            let start = press.event.locationInWindow
            guard hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 else { return }
            // A button can sit on the letters someone wants to select. Dragging from it selects them as if it weren't there.
            self.press = nil
            isSelectingText = true
            movePointer(to: nil)
            window?.makeFirstResponder(canvas)
            canvas.mouseDown(with: press.event)
        }
        if isSelectingText { canvas.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if isSelectingText {
            isSelectingText = false
            canvas.mouseUp(with: event)
        } else if let press {
            self.press = nil
            guard links.contains(press.link), target(for: press.link).contains(convert(event.locationInWindow, from: nil)) else { return }
            use(press.link, opening: press.event.modifierFlags.contains(.command))
        }
    }

    private func use(_ link: ImageLink, opening: Bool) {
        guard opening ? openLink(link) : copyLink(link) else { return }
        answer = (link, opening ? .opened : .copied)
        used = link
        showsLabel = false
        refresh()
        clearAnswer?.cancel()
        clearAnswer = Task(name: "Clear link confirmation") { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            answer = nil
            refresh()
        }
    }

    // MARK: Menu and VoiceOver

    override func menu(for event: NSEvent) -> NSMenu? { canvas.menu(for: event) }

    override func rightMouseDown(with event: NSEvent) {
        // The menu can remove a selection, so ⌘Z afterwards must reach the screenshot.
        canvas.takeFocusFromClick()
        super.rightMouseDown(with: event)
    }

    /// Right-clicking also works while a selection hides the link's button. The menu first names the address as the browser
    /// will open it, as a QR code doesn't show it.
    func menuItems(for event: NSEvent) -> [NSMenuItem] {
        let point = convert(event.locationInWindow, from: nil)
        guard let link = button(at: point)?.link ?? linkText(at: point) else { return [] }
        // Only shown, never chosen.
        let address = NSMenuItem(title: Self.shortened(link.url), action: nil, keyEquivalent: "")
        address.isEnabled = false
        return [address] + [("Copy Link", #selector(copyTarget(_:))), ("Open Link", #selector(openTarget(_:)))].map { title, action in
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = link
            return item
        }
    }

    /// The address as the browser will open it, in at most `limit` characters. What is left out comes from the middle, and
    /// the site is always shown whole.
    static func shortened(_ url: URL, limit: Int = 60) -> String {
        let address = url.absoluteString
        guard address.count > limit else { return address }
        let start = address.range(of: "://")?.upperBound ?? address.startIndex
        let end = address[start...].firstIndex { "/?#".contains($0) } ?? address.endIndex
        let head = max(address.distance(from: address.startIndex, to: end), (limit - 1) / 2), tail = max(0, limit - 1 - head)
        guard head + tail < address.count else { return address }
        return "\(address.prefix(head))…\(address.suffix(tail))"
    }

    @objc private func copyTarget(_ sender: NSMenuItem) {
        if let link = sender.representedObject as? ImageLink, links.contains(link) { use(link, opening: false) }
    }

    @objc private func openTarget(_ sender: NSMenuItem) {
        if let link = sender.representedObject as? ImageLink, links.contains(link) { use(link, opening: true) }
    }

    func linkActions() -> [NSAccessibilityCustomAction] {
        links.flatMap { link in
            let address = link.url.absoluteString.drop { $0 != "/" }.dropFirst(2).prefix(80)
            return [(String(localized: "Copy link \(address)"), false), (String(localized: "Open link \(address)"), true)].map { name, opening in
                NSAccessibilityCustomAction(name: name) { [weak self] in
                    guard let self, links.contains(link) else { return false }
                    return opening ? openLink(link) : copyLink(link)
                }
            }
        }
    }
}

/// Both views below draw in screen points. Their bounds cancel the zoom of the screenshot they sit on.
private extension NSView {
    func place(_ frame: CGRect, unit: CGFloat) {
        if self.frame.size != frame.size { needsDisplay = true }
        self.frame = frame
        setBoundsSize(CGSize(width: frame.width / unit, height: frame.height / unit))
    }

    var isDark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    func fillCard(_ rect: CGRect, radius: CGFloat, color: NSColor, border: NSColor) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = CGSize(width: 0, height: -1)
        shadow.set()
        color.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        border.setStroke()
        shape.stroke()
    }
}

private final class LinkButton: NSView {
    static let side: CGFloat = 15
    /// Room for the shadow and the ring under the pointer.
    static let margin: CGFloat = 5

    enum Face: String {
        case link, copied = "checkmark", opened = "arrow.up.right"
    }

    var link: ImageLink
    var face = Face.link { didSet { if face != oldValue { needsDisplay = true } } }
    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }

    init(link: ImageLink) {
        self.link = link
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let square = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        if isHovered {
            NSColor.systemBlue.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: square.insetBy(dx: -3.5, dy: -3.5), xRadius: 7, yRadius: 7).fill()
        }
        let answered = face != .link
        fillCard(square, radius: 4, color: answered ? .systemBlue : isDark ? NSColor(white: 0.23, alpha: 1) : .white,
                 border: answered ? .clear : isDark ? NSColor(white: 0.4, alpha: 1) : NSColor(white: 0, alpha: 0.2))
        let blue = isDark ? NSColor(srgbRed: 0.35, green: 0.66, blue: 1, alpha: 1) : .systemBlue
        let style = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(.init(paletteColors: [answered ? .white : blue]))
        guard let symbol = NSImage(systemSymbolName: face.rawValue, accessibilityDescription: nil)?.withSymbolConfiguration(style) else { return }
        symbol.draw(in: CGRect(x: square.midX - symbol.size.width / 2, y: square.midY - symbol.size.height / 2,
                               width: symbol.size.width, height: symbol.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Shows the exact address before a click. It appears at once, unlike a tooltip.
private final class LinkLabel: NSView {
    private static let padding = CGSize(width: 10, height: 6)
    private static let margin: CGFloat = 5
    private var url: URL?

    override var isFlipped: Bool { true }

    var text: String { content.string }

    private var content: NSAttributedString {
        let wrapping = NSMutableParagraphStyle()
        wrapping.lineBreakMode = .byCharWrapping
        let content = NSMutableAttributedString(string: url?.absoluteString ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: isDark ? NSColor.white : .black, .paragraphStyle: wrapping
        ])
        content.append(NSAttributedString(string: "\nClick to copy · ⌘-click to open", attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: isDark ? 0.82 : 0.32, alpha: 1)
        ]))
        return content
    }

    func show(_ url: URL, beside button: CGRect, text: CGRect, within area: CGRect, unit: CGFloat) {
        self.url = url
        needsDisplay = true
        let available = max(80, area.width / unit - 2 * (Self.margin + Self.padding.width))
        let size = content.boundingRect(with: CGSize(width: min(360, available), height: 400),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let width = (ceil(size.width) + 2 * (Self.padding.width + Self.margin)) * unit
        let height = (ceil(size.height) + 2 * (Self.padding.height + Self.margin)) * unit
        // Above the button if there is room, otherwise below the address.
        let above = button.minY - height
        let y = above >= area.minY ? above : min(max(button.maxY, text.maxY), area.maxY - height)
        let x = max(area.minX, min(button.midX - width / 2, area.maxX - width))
        place(CGRect(x: x, y: y, width: width, height: height), unit: unit)
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        fillCard(card, radius: 7, color: NSColor(white: isDark ? 0.23 : 1, alpha: 1), border: NSColor(white: isDark ? 0.33 : 0.8, alpha: 1))
        content.draw(with: card.insetBy(dx: Self.padding.width, dy: Self.padding.height),
                     options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
}
