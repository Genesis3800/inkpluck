import SwiftUI

/// Everything in the clipboard window: the list, which never moves, and the side pane to its left or right.
struct ClipboardView: View {
    let model: ClipboardModel
    var actions = WindowActions()
    let layout: PanelLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Until then, an animation would also blur and move the whole window as its glass appears for the first time.
    @State private var hasAppeared = false

    private var paneWidth: CGFloat { layout.paneWidth(model.pane, keepsReaderWidth: model.keepsReaderWidth) }

    var body: some View {
        let edge: Alignment = layout.side == .left ? .trailing : .leading
        let width = PanelMetrics.listWidth + (paneWidth > 0 ? PanelLayout.divider + paneWidth : 0)
        // The pane grows out of the list, and goes at once.
        let growth: Animation? = hasAppeared && paneWidth > 0 && !reduceMotion ? .easeOut(duration: 0.2) : nil
        HStack(spacing: 0) {
            if paneWidth > 0, layout.side == .left { pane; divider }
            ListPane(model: model, actions: actions, paneEdge: layout.side == .left ? .leading : .trailing)
                .accessibilityElement(children: .contain).accessibilityLabel("Clipboard")
            if paneWidth > 0, layout.side == .right { divider; pane }
        }
        .animation(growth) { $0.modifier(GrowingGlass(width: width, edge: edge)) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
        .onAppear { hasAppeared = true }
        // As large as the window, it would hide everything in it from macOS's search for what is under the pointer.
        .background { PanelActivator(closedByKey: { model.closedByKey }).frame(width: 0, height: 0).accessibilityHidden(true) }
    }

    private var divider: some View { Rectangle().fill(Glass.line).frame(width: PanelLayout.divider) }

    private var pane: some View {
        Group {
            if model.pane == .reader {
                ReaderPane(model: model)
            } else if let clip = model.item(model.shown)?.clip {
                TextPane(model: model, clip: clip).id(clip.id)
            }
        }
        .frame(width: paneWidth)
        .accessibilityElement(children: .contain).accessibilityLabel("Side pane")
    }
}

/// The window's glass, as wide as the part of the window that shows so far.
private struct GrowingGlass: ViewModifier, Animatable {
    var width: CGFloat
    let edge: Alignment

    nonisolated var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func body(content: Content) -> some View {
        // A pane closed while it still grows leaves the rest of that animation running, which must not narrow the list.
        content.frame(width: max(width, PanelMetrics.listWidth), alignment: edge).modifier(GlassSurface())
    }
}
