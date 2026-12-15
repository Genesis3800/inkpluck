import AppKit
import Observation
import SwiftUI

struct SelectionCanvas: NSViewRepresentable {
    /// What a picture looks like before anyone zooms.
    enum Opening: Equatable {
        /// All of it, edge to edge.
        case whole
        /// With room around it, and never larger than it was on screen. A picture taller than this many times its width
        /// would shrink to a strip, so it opens by its width, from the top.
        case framed(tallerThan: CGFloat)
    }

    let image: NSImage
    var fragmentMap: FragmentMap?
    var fragments: [SelectedFragment] = []
    var beginTextInteraction: () -> Void = {}
    var commitFragment: (FragmentSpan, Bool) -> Void = { _, _ in }
    var removeFragment: (UUID) -> Void = { _ in }
    var removeNewestSelection: () -> Bool = { false }
    var restoreRemovedSelection: () -> Bool = { false }
    var copyFragments: () -> Void = {}
    var unmappedAddition: () -> Void = {}
    var unlocatedText: () -> Void = {}
    var cellSelection: CanvasCellSelection?
    var links: [ImageLink] = []
    var copyLink: (ImageLink) -> Bool = { _ in false }
    var openLink: (ImageLink) -> Bool = { _ in false }
    /// Where a search's words are, in image pixels.
    var matches: [CGRect] = []
    var keyboard: CanvasKeyboard?
    var opening = Opening.whole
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
        view.fragments.removeNewestSelection = { false }
        view.fragments.restoreRemovedSelection = { false }
        view.fragments.copyFragments = {}
        view.fragments.unmappedAddition = {}
        view.fragments.unlocatedText = {}
        view.fragments.cellSelection = nil
        view.fragments.keyboard = nil
        view.linkButtons.copyLink = { _ in false }
        view.linkButtons.openLink = { _ in false }
    }
}

@MainActor @Observable
final class CanvasZoom {
    /// The largest zoom, in the toolbar's percent, where 100% is the size the picture had on screen. Fit is the smallest,
    /// so a picture that is already past this size at Fit stays at Fit.
    static let maxZoomPercent: CGFloat = 200
    fileprivate(set) var percent = 100
    fileprivate(set) var canZoomIn = true
    fileprivate(set) var canZoomOut = true
    /// The picture is as it was opened, and stays so when the pane changes its size.
    fileprivate(set) var isFitted = true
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

private struct ZoomState: Equatable {
    let percent: Int
    let canZoomIn: Bool
    let canZoomOut: Bool
    let isFitted: Bool
}

/// AppKit normally pins small documents to one edge; center the screenshot on each axis that fits.
private final class ImageClipView: NSClipView {
    /// A click beside the picture is a click on the screenshot too, also as the first click in an inactive panel. It goes
    /// on to the scroll view, which gives the screenshot the keyboard.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
            if oldValue != fitsImage { updateScrollers() }
        }
    }
    private var opening = SelectionCanvas.Opening.whole
    /// The picture is opened by its width and scrolls down.
    private var opensByWidth = false { didSet { if oldValue != opensByWidth { updateScrollers() } } }
    /// Around a framed picture, in points.
    private static let margin: CGFloat = 24
    private var pendingViewport: ImageViewport?
    fileprivate var manualViewport: ImageViewport? {
        fitsImage ? nil : pendingViewport ?? ImageViewport(scale: magnification, origin: contentView.bounds.origin)
    }
    private var lastViewport = CGSize.zero
    private var shadowScale: CGFloat = 0
    private var lastReported: ZoomState?
    fileprivate var pixelsPerPoint: CGFloat = 1
    /// Between the start and end of a pinch. AppKit lets a pinch go a little past a limit and springs back when it ends.
    private var liveMagnifying = false
    /// Whether the screenshot has keyboard focus. Only then does a pinch zoom it. A pinch that has begun still ends.
    private var canvasFocused = false {
        didSet { if !liveMagnifying { allowsMagnification = canvasFocused } }
    }
    /// A zoom this close to a limit counts as the limit. AppKit slows a pinch down near a limit, so one can end just short of it.
    private static let limitTolerance: CGFloat = 1.02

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
        // A pinch zooms only while the screenshot has keyboard focus. The zoom buttons work either way.
        allowsMagnification = false
        autohidesScrollers = true
        minMagnification = 0.0001
        maxMagnification = 16
        screenshot.imageScaling = .scaleProportionallyUpOrDown
        screenshot.imageAlignment = .alignCenter
        screenshot.isEditable = false
        screenshot.allowsCutCopyPaste = false
        screenshot.setAccessibilityLabel("Displayed image")
        screenshot.setAccessibilityHelp(Self.textHelp)
        documentView = screenshot
        fragments.frame = screenshot.bounds
        fragments.autoresizingMask = [.width, .height]
        screenshot.addSubview(fragments)
        fragments.linkButtons = linkButtons
        linkButtons.frame = screenshot.bounds
        linkButtons.autoresizingMask = [.width, .height]
        screenshot.addSubview(linkButtons)
        fragments.focusChanged = { [weak self] focused in self?.canvasFocused = focused }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(liveMagnifyStarted(_:)), name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        center.addObserver(self, selector: #selector(liveMagnifyEnded(_:)), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if liveMagnifying { finishPinch() }
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
    }

    /// Legacy scrollers reserve space and can trigger each other at an exact-fit scale.
    private func updateScrollers() {
        hasHorizontalScroller = !fitsImage
        hasVerticalScroller = !fitsImage || opensByWidth
    }

    private static let textHelp = "Drag to select text, or Command-drag to add another selection. Press Delete to remove the latest selection."
    private static let cellHelp = "Drag across cells or resize a corner. Command-drag to add rows in the same columns. " +
        "Press Delete to remove the latest selection."

    fileprivate func detachZoom() { controls?.detach(self) }

    /// An image view hides what lies on it from VoiceOver, so the words are found here, beside the picture.
    override func accessibilityChildren() -> [Any]? {
        (super.accessibilityChildren() ?? []) + (fragments.isAccessibilityElement() ? [fragments] : [])
    }

    func display(_ canvas: SelectionCanvas) {
        let newImage = screenshot.image !== canvas.image
        if controls !== canvas.zoom || newImage {
            if controls !== canvas.zoom { detachZoom() }
            controls = canvas.zoom
            pendingViewport = canvas.zoom.attach(self, image: canvas.image)
            fitsImage = pendingViewport == nil
            lastViewport = .zero
            lastReported = nil
            shadowScale = 0
            fragments.cancelGesture()
            fragments.forgetWords()
            linkButtons.reset()
            screenshot.image = canvas.image
            // One document unit per bitmap pixel keeps zoom, OCR rectangles and hit testing aligned.
            screenshot.setFrameSize(canvas.image.size)
        }
        fragments.sourceSize = canvas.image.size
        if pixelsPerPoint != canvas.pixelsPerPoint {
            pixelsPerPoint = max(0.01, canvas.pixelsPerPoint)
            lastReported = nil
        }
        if opening != canvas.opening {
            opening = canvas.opening
            lastViewport = .zero
            // A wide scroller's track would cover the glass beside the picture.
            if opening != .whole { scrollerStyle = .overlay }
        }
        fragments.map = canvas.fragmentMap
        let selectsCells = canvas.cellSelection?.isActive == true
        let changingTool = fragments.isSelectingCells != selectsCells
        if changingTool { fragments.cancelGesture() }
        fragments.cellSelection = canvas.cellSelection
        fragments.matches = canvas.matches
        let highlights = selectsCells ? [] : canvas.fragments.map { FragmentHighlight(id: $0.id, span: $0.span) }
        if changingTool {
            screenshot.setAccessibilityHelp(selectsCells ? Self.cellHelp : Self.textHelp)
        }
        if newImage || fragments.highlights != highlights || linkButtons.links != canvas.links {
            fragments.highlights = highlights
            linkButtons.links = canvas.links
            screenshot.setAccessibilityCustomActions(fragments.removalActions() + linkButtons.linkActions())
        }
        fragments.beginTextInteraction = canvas.beginTextInteraction
        fragments.commitFragment = canvas.commitFragment
        fragments.removeFragment = canvas.removeFragment
        fragments.removeNewestSelection = canvas.removeNewestSelection
        fragments.restoreRemovedSelection = canvas.restoreRemovedSelection
        fragments.copyFragments = canvas.copyFragments
        fragments.unmappedAddition = canvas.unmappedAddition
        fragments.unlocatedText = canvas.unlocatedText
        linkButtons.copyLink = canvas.copyLink
        linkButtons.openLink = canvas.openLink
        fragments.keyboard = canvas.keyboard
        canvas.keyboard?.move(to: fragments)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let image = screenshot.image else { return }
        let viewport = contentView.frame.size
        guard viewport.width > 1, viewport.height > 1 else { return }
        let (rest, smallest) = openingScales(for: image.size)
        guard rest.isFinite, smallest > 0 else { return }
        let changed = viewport != lastViewport
        lastViewport = viewport
        opensByWidth = rest > smallest
        // Seeing all of the picture is the smallest zoom and the cap the largest, also for AppKit's own pinch handling.
        // AppKit refuses a smallest zoom above the largest, even for a moment.
        let largest = max(rest, CanvasZoom.maxZoomPercent / 100 / pixelsPerPoint)
        if smallest > maxMagnification {
            maxMagnification = largest
            minMagnification = smallest
        } else {
            minMagnification = smallest
            maxMagnification = largest
        }
        if let saved = pendingViewport {
            pendingViewport = nil
            setScale(saved.scale)
            scroll(to: saved.origin)
        } else if fitsImage && changed {
            setScale(rest)
            if opensByWidth {
                scroll(to: CGPoint(x: 0, y: image.size.height))
                flashScrollers()
            }
        }
        // AppKit doesn't move the zoom into a changed range itself. A zoom at Fit keeps fitting from then on.
        if !fitsImage && !liveMagnifying {
            if magnification <= smallest * Self.limitTolerance {
                fitsImage = !opensByWidth
                setScale(smallest)
            } else if magnification > maxMagnification {
                setScale(maxMagnification)
            }
        }
        reportZoom()
    }

    /// The zoom a picture opens at, and the smallest one. They differ only for a picture that opens by its width.
    private func openingScales(for size: CGSize) -> (rest: CGFloat, smallest: CGFloat) {
        guard case .framed(let aspect) = opening else {
            let fit = min(bounds.width / size.width, bounds.height / size.height)
            return (fit, fit)
        }
        let byWidth = min(1 / pixelsPerPoint, max(1, bounds.width - 2 * Self.margin) / size.width)
        let all = min(byWidth, max(1, bounds.height - 2 * Self.margin) / size.height)
        return (size.height > aspect * size.width ? byWidth : all, all)
    }

    /// A light shadow under a framed picture, the same on screen at every zoom.
    private func updateShadow() {
        guard opening != .whole, magnification != shadowScale else { return }
        shadowScale = magnification
        screenshot.wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 12 / magnification
        shadow.shadowOffset = CGSize(width: 0, height: -3 / magnification)
        screenshot.shadow = shadow
        screenshot.layer?.shadowPath = CGPath(rect: screenshot.bounds, transform: nil)
    }

    private func scroll(to origin: CGPoint) {
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size)).origin)
        reflectScrolledClipView(contentView)
    }

    fileprivate func fitImage() {
        pendingViewport = nil
        fitsImage = true
        lastViewport = .zero
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    fileprivate func zoom(to scale: CGFloat) {
        // Zooming out as far as Fit goes back to fitting the picture in the panel.
        if !opensByWidth, min(scale, maxMagnification) <= minMagnification * Self.limitTolerance {
            fitImage()
            return
        }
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
        guard allowsMagnification else { return }
        pendingViewport = nil
        fitsImage = false
        super.magnify(with: event)
        linkButtons.refresh()
        fragments.viewportChanged()
        reportZoom()
    }

    @objc private func liveMagnifyStarted(_ note: Notification) {
        liveMagnifying = true
        pendingViewport = nil
        fitsImage = false
    }

    @objc private func liveMagnifyEnded(_ note: Notification) { finishPinch() }

    /// A pinch whose end never arrives, as when the panel closes or Inkpluck stops being active during it, ends here.
    @objc private func windowResignedKey(_ note: Notification) { if liveMagnifying { finishPinch() } }

    private func finishPinch() {
        liveMagnifying = false
        allowsMagnification = canvasFocused
        // A pinch out to Fit, or past it, goes back to fitting the picture in the panel.
        if !fitsImage && !opensByWidth && magnification <= minMagnification * Self.limitTolerance {
            fitImage()
        } else if magnification >= maxMagnification / Self.limitTolerance {
            setScale(maxMagnification)
        }
        reportZoom()
    }

    /// A click beside the picture is a click on the screenshot too: it takes the keyboard, for Delete, ⌘Z and pinching.
    override func mouseDown(with event: NSEvent) {
        fragments.takeFocusFromClick()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        linkButtons.refresh()
        fragments.viewportChanged()
        reportZoom()
    }

    private func reportZoom() {
        updateShadow()
        guard let controls else { return }
        let state = ZoomState(percent: Int((magnification * pixelsPerPoint * 100).rounded()),
                              // A largest zoom within the tolerance of Fit counts as Fit.
                              canZoomIn: magnification < maxMagnification / 1.0001 && maxMagnification > minMagnification * Self.limitTolerance,
                              canZoomOut: magnification > minMagnification * Self.limitTolerance,
                              isFitted: fitsImage)
        guard state != lastReported else { return }
        lastReported = state
        // AppKit can report a change from inside updateNSView or layout.
        Task { @MainActor [weak self, weak controls] in
            guard let self, let controls, controls.view === self, lastReported == state else { return }
            if controls.percent != state.percent { controls.percent = state.percent }
            if controls.canZoomIn != state.canZoomIn { controls.canZoomIn = state.canZoomIn }
            if controls.canZoomOut != state.canZoomOut { controls.canZoomOut = state.canZoomOut }
            if controls.isFitted != state.isFitted { controls.isFitted = state.isFitted }
        }
    }
}
