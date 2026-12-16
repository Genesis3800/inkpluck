import CoreGraphics

/// Where the clipboard window sits. Its list hangs below the menu bar icon and stays there until the window closes. The side
/// pane opens to the right of the list if the reader fits there, otherwise to the left, or else where there is more room.
struct PanelLayout: Equatable {
    enum Side { case left, right }

    /// The gap to the menu bar and to the screen's edges.
    static let margin: CGFloat = 8
    static let divider: CGFloat = 1
    /// The reader is of little use when it is narrower. Only a very small screen makes it so.
    static let narrowestReader: CGFloat = 420

    let list: CGRect
    let side: Side
    /// As wide as it should be, or as fits beside the list.
    let readerWidth: CGFloat

    /// `icon` is nil when the icon isn't on any screen. The list then hangs from the right end of the menu bar.
    init(icon: CGRect?, visible: CGRect) {
        // With a menu bar that hides itself, the visible part of the screen can reach up behind the icon.
        let top = min(visible.maxY, icon?.minY ?? visible.maxY)
        let area = CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: top - visible.minY)
            .insetBy(dx: Self.margin, dy: Self.margin)
        let size = CGSize(width: PanelMetrics.listWidth, height: min(PanelMetrics.height, area.height))
        let wanted = min(PanelMetrics.readerPaneWidth, area.width - size.width - Self.divider)
        var x = ((icon?.midX ?? area.maxX) - size.width / 2).rounded()
        x = min(max(x, area.minX), area.maxX - size.width)

        let left = x - Self.divider - area.minX, right = area.maxX - x - size.width - Self.divider
        side = right >= wanted || (left < wanted && right >= left) ? .right : .left
        readerWidth = max(min(side == .left ? left : right, wanted), min(Self.narrowestReader, wanted))
        // On a small screen, an icon near the middle leaves too little room on both sides. The list then gives way a little.
        let pane = readerWidth + Self.divider
        x = side == .left ? max(x, area.minX + pane) : min(x, area.maxX - pane - size.width)
        list = CGRect(origin: CGPoint(x: x, y: area.maxY - size.height), size: size)
    }

    /// The window has room for the reader from the start, so the list doesn't have to move when the pane opens. Where no pane
    /// shows, the window is clear, and clicks go to what is behind it.
    var window: CGRect { visiblePart(paneWidth: readerWidth) }

    /// The part of the window that shows with a pane of this width, or with none.
    func visiblePart(paneWidth: CGFloat) -> CGRect {
        guard paneWidth > 0 else { return list }
        let pane = paneWidth + Self.divider
        return CGRect(x: list.minX - (side == .left ? pane : 0), y: list.minY, width: list.width + pane, height: list.height)
    }

    /// `keepsReaderWidth` says that the pane has shown a picture since it opened. A text then doesn't make it narrower.
    func paneWidth(_ pane: ClipboardModel.Pane, keepsReaderWidth: Bool) -> CGFloat {
        switch pane {
        case .closed: 0
        case .text where !keepsReaderWidth: min(PanelMetrics.textPaneWidth, readerWidth)
        case .text, .reader: readerWidth
        }
    }
}
