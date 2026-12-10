import AppKit
import Observation
import SwiftUI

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
    /// Pixels per point at the size the picture had on screen. The zoom calls that size 100%.
    var pixelsPerPoint: CGFloat = 1
    let zoom: CanvasZoom

    func makeNSView(context: Context) -> SelectionScrollView {
        SelectionScrollView(frame: .zero)
    }

    func updateNSView(_ view: SelectionScrollView, context: Context) {
        view.display(self)
    }

    static func dismantleNSView(_ view: SelectionScrollView, coordinator: ()) {
        view.detachZoom()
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
    @ObservationIgnored private weak var image: NSImage?
    @ObservationIgnored private var savedViewport: ImageViewport?

    // The transcript replaces the native canvas. Keep only its coordinates until the image returns.
    fileprivate func attach(_ canvas: SelectionScrollView, image: NSImage) -> ImageViewport? {
        let viewport = self.image === image ? (view?.manualViewport ?? savedViewport) : nil
        self.image = image
        view = canvas
        savedViewport = nil
        return viewport
    }

    fileprivate func detach(_ canvas: SelectionScrollView) {
        guard view === canvas else { return }
        savedViewport = canvas.manualViewport
        view = nil
    }

    func fit() { view?.fitImage() }
    /// The size the picture had on screen.
    func actualSize() { if let view { view.zoom(to: 1 / view.pixelsPerPoint) } }
    func zoomIn() { if let view { view.zoom(to: view.magnification * 1.25) } }
    func zoomOut() { if let view { view.zoom(to: view.magnification / 1.25) } }
}

private struct ImageViewport {
    let scale: CGFloat
    let origin: CGPoint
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
    private var fitsImage = true {
        didSet {
            guard oldValue != fitsImage else { return }
            // Legacy scrollers reserve space and can trigger each other at an exact-fit scale.
            hasHorizontalScroller = !fitsImage
            hasVerticalScroller = !fitsImage
        }
    }
    private var pendingViewport: ImageViewport?
    fileprivate var manualViewport: ImageViewport? {
        fitsImage ? nil : pendingViewport ?? ImageViewport(scale: magnification, origin: contentView.bounds.origin)
    }
    private var lastViewport = CGSize.zero
    private var lastReportedPercent: Int?
    fileprivate var pixelsPerPoint: CGFloat = 1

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
        allowsMagnification = true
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

    fileprivate func detachZoom() { controls?.detach(self) }

    func display(_ canvas: SelectionCanvas) {
        let newImage = screenshot.image !== canvas.image
        if controls !== canvas.zoom || newImage {
            if controls !== canvas.zoom { detachZoom() }
            controls = canvas.zoom
            pendingViewport = canvas.zoom.attach(self, image: canvas.image)
            fitsImage = pendingViewport == nil
            lastViewport = .zero
            lastReportedPercent = nil
            fragments.cancelGesture()
            linkButtons.reset()
            screenshot.image = canvas.image
            // One document unit per bitmap pixel keeps zoom, OCR rectangles and hit testing aligned.
            screenshot.setFrameSize(canvas.image.size)
        }
        fragments.sourceSize = canvas.image.size
        if pixelsPerPoint != canvas.pixelsPerPoint {
            pixelsPerPoint = max(0.01, canvas.pixelsPerPoint)
            lastReportedPercent = nil
        }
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
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let image = screenshot.image else { return }
        let viewport = contentView.frame.size
        guard viewport.width > 1, viewport.height > 1 else { return }
        let changed = viewport != lastViewport
        lastViewport = viewport
        if let saved = pendingViewport {
            pendingViewport = nil
            setScale(saved.scale)
            let proposed = CGRect(origin: saved.origin, size: contentView.bounds.size)
            contentView.scroll(to: contentView.constrainBoundsRect(proposed).origin)
            reflectScrolledClipView(contentView)
        } else if fitsImage && changed {
            setScale(min(bounds.width / image.size.width, bounds.height / image.size.height))
        }
        reportZoom()
    }

    fileprivate func fitImage() {
        pendingViewport = nil
        fitsImage = true
        lastViewport = .zero
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    fileprivate func zoom(to scale: CGFloat) {
        pendingViewport = nil
        fitsImage = false
        setScale(scale)
        reportZoom()
    }

    private func setScale(_ scale: CGFloat) {
        let value = min(maxMagnification, max(minMagnification, scale))
        guard abs(value - magnification) > 0.000001 else { return }
        let bounds = contentView.bounds
        setMagnification(value, centeredAt: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    override func magnify(with event: NSEvent) {
        pendingViewport = nil
        fitsImage = false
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
        let percent = Int((magnification * pixelsPerPoint * 100).rounded())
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
