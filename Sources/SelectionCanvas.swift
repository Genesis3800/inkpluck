import AppKit
import Observation
import SwiftUI

/// The compact preview fits its image. Supplying zoom controls enables a scrollable Full View.
struct SelectionCanvas: NSViewRepresentable {
    let image: NSImage
    var fragmentMap: FragmentMap?
    var fragments: [SelectedFragment] = []
    var beginTextInteraction: () -> Void = {}
    var commitFragment: (FragmentSpan, Bool) -> Void = { _, _ in }
    var removeFragment: (UUID) -> Void = { _ in }
    var copyFragments: () -> Void = {}
    var unmappedAddition: () -> Void = {}
    var unlocatedText: () -> Void = {}
    var cellSelection: CanvasCellSelection?
    var links: [ImageLink] = []
    var copyLink: (ImageLink) -> Bool = { _ in false }
    var openLink: (ImageLink) -> Bool = { _ in false }
    var zoom: CanvasZoom?

    func makeNSView(context: Context) -> SelectionScrollView {
        SelectionScrollView(frame: .zero)
    }

    func updateNSView(_ view: SelectionScrollView, context: Context) {
        view.display(self)
    }

    static func dismantleNSView(_ view: SelectionScrollView, coordinator: ()) {
        view.fragments.cancelGesture()
        view.fragments.beginTextInteraction = {}
        view.fragments.commitFragment = { _, _ in }
        view.fragments.removeFragment = { _ in }
        view.fragments.copyFragments = {}
        view.fragments.unmappedAddition = {}
        view.fragments.unlocatedText = {}
        view.fragments.cellSelection = nil
        view.linkButtons.copyLink = { _ in false }
        view.linkButtons.openLink = { _ in false }
    }
}

@MainActor @Observable
final class CanvasZoom {
    fileprivate(set) var percent = 100
    @ObservationIgnored fileprivate weak var view: SelectionScrollView?

    func fit() { view?.fitImage() }
    func actualSize() { view?.zoom(to: 1) }
    func zoomIn() { if let view { view.zoom(to: view.magnification * 1.25) } }
    func zoomOut() { if let view { view.zoom(to: view.magnification / 1.25) } }
}

/// AppKit normally pins small documents to one edge; center the screenshot on each axis that fits.
private final class ImageClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard let frame = documentView?.frame else { return bounds }
        if frame.width < bounds.width { bounds.origin.x = frame.midX - bounds.width / 2 }
        if frame.height < bounds.height { bounds.origin.y = frame.midY - bounds.height / 2 }
        return bounds
    }
}

@MainActor
final class SelectionScrollView: NSScrollView {
    private let screenshot = NSImageView()
    let fragments: FragmentSelectionView
    let linkButtons: LinkButtonsView
    private weak var controls: CanvasZoom?
    private enum Framing { case opening, fit, manual }
    private var framing: Framing = .opening
    private var openingTarget: CGRect?
    private var lastViewport = CGSize.zero
    private var lastReportedPercent: Int?

    override init(frame: CGRect) {
        let fragments = FragmentSelectionView()
        self.fragments = fragments
        linkButtons = LinkButtonsView(canvas: fragments)
        super.init(frame: frame)
        borderType = .noBorder
        drawsBackground = false
        let clip = ImageClipView()
        clip.drawsBackground = false
        contentView = clip
        autohidesScrollers = true
        minMagnification = 0.0001
        maxMagnification = 16
        screenshot.imageScaling = .scaleProportionallyUpOrDown
        screenshot.imageAlignment = .alignCenter
        screenshot.isEditable = false
        screenshot.allowsCutCopyPaste = false
        screenshot.setAccessibilityLabel("Displayed image")
        screenshot.setAccessibilityHelp("Drag to select text, or Command-drag to add another selection.")
        documentView = screenshot
        fragments.frame = screenshot.bounds
        fragments.autoresizingMask = [.width, .height]
        screenshot.addSubview(fragments)
        fragments.linkButtons = linkButtons
        linkButtons.frame = screenshot.bounds
        linkButtons.autoresizingMask = [.width, .height]
        screenshot.addSubview(linkButtons)
    }

    required init?(coder: NSCoder) { nil }

    func display(_ canvas: SelectionCanvas) {
        let expanded = canvas.zoom != nil
        let newImage = screenshot.image !== canvas.image
        if controls !== canvas.zoom || newImage {
            if controls?.view === self { controls?.view = nil }
            controls = canvas.zoom
            controls?.view = self
            if !expanded, allowsMagnification { magnification = 1 }
            allowsMagnification = expanded
            hasHorizontalScroller = expanded
            hasVerticalScroller = expanded
            framing = .opening
            openingTarget = nil
            lastViewport = .zero
            lastReportedPercent = nil
            fragments.cancelGesture()
            linkButtons.reset()
            screenshot.image = canvas.image
            if expanded {
                // One document unit per bitmap pixel keeps zoom, OCR rectangles and hit testing aligned.
                screenshot.setFrameSize(canvas.image.size)
            }
        }
        fragments.sourceSize = canvas.image.size
        fragments.map = canvas.fragmentMap
        let changingTool = (fragments.cellSelection == nil) != (canvas.cellSelection == nil)
        if changingTool { fragments.cancelGesture() }
        fragments.cellSelection = canvas.cellSelection
        let highlights = canvas.cellSelection == nil ? canvas.fragments.map { FragmentHighlight(id: $0.id, span: $0.span) } : []
        if changingTool {
            screenshot.setAccessibilityHelp(canvas.cellSelection == nil ? "Drag to select text, or Command-drag to add another selection." :
                                               "Drag across cells or resize a corner. Command-drag to add rows in the same columns.")
        }
        if newImage || fragments.highlights != highlights || linkButtons.links != canvas.links {
            fragments.highlights = highlights
            linkButtons.links = canvas.links
            screenshot.setAccessibilityCustomActions(fragments.removalActions() + linkButtons.linkActions())
        }
        fragments.beginTextInteraction = canvas.beginTextInteraction
        fragments.commitFragment = canvas.commitFragment
        fragments.removeFragment = canvas.removeFragment
        fragments.copyFragments = canvas.copyFragments
        fragments.unmappedAddition = canvas.unmappedAddition
        fragments.unlocatedText = canvas.unlocatedText
        linkButtons.copyLink = canvas.copyLink
        linkButtons.openLink = canvas.openLink
        if expanded && framing == .opening {
            if let selection = canvas.cellSelection, let table = selection.tables.first(where: { $0.id == selection.tableID }),
               let row = selection.rows.min(), table.rows.indices.contains(row), let columns = selection.columns {
                openingTarget = table.bounds(rows: row...row, columns: columns)
            } else {
                openingTarget = highlights.first?.span.boxes.first ?? canvas.fragmentMap?.firstTextBounds
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let image = screenshot.image else { return }
        let viewport = contentView.frame.size
        guard viewport.width > 1, viewport.height > 1 else { return }
        let changed = viewport != lastViewport
        lastViewport = viewport
        guard controls != nil else {
            if screenshot.frame.size != viewport { screenshot.setFrameSize(viewport) }
            return
        }
        // Both autohiding scrollers disappear at Fit, including when the system uses legacy scrollers.
        let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
        switch framing {
        case .opening:
            if let target = openingTarget {
                // Preserve the overview when it is already legible. Enlarge small lettering to ~22pt.
                framing = .manual
                let height = max(1, min(target.height, target.width))
                let readable = max(min(1, fit), min(maxMagnification, 22 / height))
                setScale(readable)
                center(on: target)
            } else if changed {
                setScale(fit)
            }
        case .fit:
            if changed { setScale(fit) }
        case .manual:
            break
        }
        reportZoom()
    }

    fileprivate func fitImage() {
        framing = .fit
        lastViewport = .zero
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    fileprivate func zoom(to scale: CGFloat) {
        framing = .manual
        setScale(scale)
        reportZoom()
    }

    private func setScale(_ scale: CGFloat) {
        let value = min(maxMagnification, max(minMagnification, scale))
        guard abs(value - magnification) > 0.000001 else { return }
        let bounds = contentView.bounds
        setMagnification(value, centeredAt: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    private func center(on target: CGRect) {
        let bounds = contentView.bounds
        // A long line might extend across several screens. Keep its beginning in view.
        let focus = CGPoint(x: min(target.midX, target.minX + bounds.width * 0.4), y: target.midY)
        let point = contentView.convert(focus, from: fragments)
        let proposed = CGRect(x: point.x - bounds.width / 2, y: point.y - bounds.height / 2,
                              width: bounds.width, height: bounds.height)
        contentView.scroll(to: contentView.constrainBoundsRect(proposed).origin)
        reflectScrolledClipView(contentView)
    }

    override func scrollWheel(with event: NSEvent) {
        if controls != nil, framing == .opening { framing = .manual }
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        if controls != nil { framing = .manual }
        super.magnify(with: event)
        linkButtons.refresh()
        reportZoom()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        linkButtons.refresh()
        reportZoom()
    }

    private func reportZoom() {
        guard let controls else { return }
        let percent = Int((magnification * 100).rounded())
        guard percent != lastReportedPercent else { return }
        lastReportedPercent = percent
        // AppKit can report a change from inside updateNSView or layout.
        Task { @MainActor [weak self, weak controls] in
            guard let self, let controls, controls.view === self, lastReportedPercent == percent,
                  controls.percent != percent else { return }
            controls.percent = percent
        }
    }
}
