import AppKit
import SwiftUI
import VisionKit

/// AppKit schedules trackpad scrolling against the window's screen, even in an off-screen test.
final class GestureTestPanel: NSPanel {
    override var screen: NSScreen? { super.screen ?? NSScreen.main }
    /// Counted instead of handled, since a borderless panel's own handling would sound the alert.
    private(set) var cancelRequests = 0
    override func cancelOperation(_ sender: Any?) { cancelRequests += 1 }
    /// Keys that nothing handled, which would sound the alert.
    private(set) var unhandledKeys = 0
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { unhandledKeys += 1 } else { super.noResponder(for: eventSelector) }
    }
}

final class PinchEvent: NSEvent {
    let target: NSWindow
    let point: CGPoint
    let amount: CGFloat
    let gesturePhase: NSEvent.Phase

    init(_ phase: NSEvent.Phase, in window: NSWindow, at point: CGPoint, amount: CGFloat) {
        self.target = window
        self.point = point
        self.amount = amount
        self.gesturePhase = phase
        super.init()
    }

    required init?(coder: NSCoder) { nil }
    override var type: NSEvent.EventType { .magnify }
    override var phase: NSEvent.Phase { gesturePhase }
    override var magnification: CGFloat { amount }
    override var locationInWindow: CGPoint { point }
    override var window: NSWindow? { target }
    override var timestamp: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

@MainActor
enum PanelZoomChecks {
    /// A pinch sent through the window as a trackpad sends it, in small steps. Each step multiplies the zoom by 1 + step.
    static func pinch(_ steps: [CGFloat], in window: NSWindow, at point: CGPoint) async throws {
        window.sendEvent(PinchEvent(.began, in: window, at: point, amount: 0))
        for step in steps {
            window.sendEvent(PinchEvent(.changed, in: window, at: point, amount: step))
            try await Task.sleep(for: .milliseconds(10))
        }
        window.sendEvent(PinchEvent(.ended, in: window, at: point, amount: 0))
        // AppKit springs back from past a limit after the pinch ends.
        try await Task.sleep(for: .milliseconds(400))
    }

    /// A click sent through the window, at a point in window coordinates.
    static func click(in window: NSWindow, at point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw CheckFailure("Missing click.")
            }
            window.sendEvent(event)
        }
    }

    /// A point in the grey area beside the picture, in window coordinates.
    static func margin(of scroll: NSScrollView) throws -> CGPoint {
        guard let document = scroll.documentView else { throw CheckFailure("Missing screenshot.") }
        let picture = document.convert(document.bounds, to: scroll)
        let area = scroll.bounds
        let point = picture.minY - area.minY > 6 ? CGPoint(x: area.midX, y: area.minY + 3)
                  : picture.minX - area.minX > 6 ? CGPoint(x: area.minX + 3, y: area.midY) : nil
        guard let point, !picture.contains(point) else { throw CheckFailure("The picture has no margin.") }
        return scroll.convert(point, to: nil)
    }

    static func isEnabled(_ id: String, in host: NSView) -> Bool? {
        host.layoutSubtreeIfNeeded()
        return accessibilityButton(id, in: host)?.isAccessibilityEnabled?()
    }

    /// macOS lines the menu bar panel up with its icon, and when it doesn't fit to the right of the icon it lines up the
    /// panel's right edge instead, which put most of it past the left edge of a 1352-point screen with the icon left of
    /// the notch.
    private static func checkPlacement(model: PanelModel) async throws {
        let notched = CGRect(x: 0, y: 0, width: 1352, height: 849)
        func fitted(_ x: CGFloat, _ y: CGFloat = 189, in visible: CGRect = notched) -> CGRect {
            PanelPlacement.fitted(CGRect(x: x, y: y, width: 998, height: 660), in: visible)
        }
        try check(fitted(-555) == CGRect(x: 1352 - 8 - 998, y: 189, width: 998, height: 660),
                  "A panel lined up with an icon left of the notch moves right onto the screen, at full size, still under its icon")
        try check(PanelPlacement.fitted(CGRect(x: -935, y: 189, width: 1336, height: 660), in: notched).minX == 8,
                  "A panel as wide as the screen allows sits 8 points from each edge")
        try check(fitted(412).minX == 1352 - 8 - 998, "A panel past the right edge of the screen moves left onto it")
        try check(fitted(200) == CGRect(x: 200, y: 189, width: 998, height: 660), "A panel inside the screen stays where macOS put it")
        try check(fitted(200, -40).minY == 0 && fitted(200, 189).minY == 189, "Only a panel past the bottom of the screen moves up")
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        try check(fitted(-2500, in: left).minX == -8 - 998 && fitted(-600, in: left).minX == -8 - 998,
                  "A panel fits a screen to the left of the main one, whose coordinates are negative")
        let screens = [(frame: CGRect(x: 0, y: 0, width: 1352, height: 878), visible: notched),
                       (frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), visible: left)]
        let overhang = CGRect(x: -555, y: 189, width: 998, height: 660)
        try check(PanelPlacement.visibleFrame(for: overhang, screens: Array(screens.prefix(1)), mouse: .zero) == notched,
                  "A panel on one screen fits that screen")
        try check(PanelPlacement.visibleFrame(for: overhang, screens: screens, mouse: CGPoint(x: 430, y: 865)) == notched,
                  "A panel that hangs onto the next screen fits the screen whose icon was clicked")
        try check(PanelPlacement.visibleFrame(for: overhang, screens: screens, mouse: CGPoint(x: 5000, y: 5000)) == notched,
                  "Without a click on either screen, as with VoiceOver, a panel fits the screen whose menu bar it hangs from")
        // Two screens with their tops lined up: the panel hangs from both menu bars' height, so the click decides.
        let level = [screens[0], (frame: CGRect(x: -1920, y: -202, width: 1920, height: 1080), visible: CGRect(x: -1920, y: -202, width: 1920, height: 1051))]
        try check(PanelPlacement.visibleFrame(for: overhang, screens: level, mouse: CGPoint(x: 430, y: 878)) == notched,
                  "A click on the top row of the menu bar counts for that screen")

        // The panel's own window moves itself back, without being shown: it is never ordered in.
        guard let screen = NSScreen.main else { throw CheckFailure("No screen.") }
        let visible = screen.visibleFrame
        let window = NSPanel(contentRect: CGRect(x: -16000, y: -16000, width: 998, height: 660),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        defer { window.contentView = nil }
        window.contentView = NSHostingView(rootView: PanelView(model: model, keepsOnScreen: true))
        window.contentView?.layoutSubtreeIfNeeded()
        let offLeft = CGPoint(x: visible.minX - 555, y: visible.maxY - window.frame.height)
        window.setFrameOrigin(offLeft)
        let placed = CGRect(origin: offLeft, size: window.frame.size)
        let realScreens = NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) }
        let home = PanelPlacement.visibleFrame(for: placed, screens: realScreens, mouse: NSEvent.mouseLocation) ?? visible
        let expected = PanelPlacement.fitted(placed, in: home)
        try await waitUntil("the menu bar panel moving back onto the screen", timeout: .seconds(5)) { window.frame == expected }
        try check(home.insetBy(dx: PanelPlacement.margin - 0.5, dy: -0.5).contains(window.frame) && window.frame.maxY == placed.maxY,
                  "The menu bar panel moves onto the screen and keeps hanging from the menu bar")
        // The checks' own panels sit far off the screen on purpose, and stay there.
        window.contentView = NSHostingView(rootView: PanelView(model: model))
        window.contentView?.layoutSubtreeIfNeeded()
        window.setFrameOrigin(offLeft)
        try await Task.sleep(for: .milliseconds(100))
        try check(window.frame.origin == offLeft, "A panel that isn't the menu bar panel stays where it is put")
    }

    private static func checkLegacyFit() throws {
        let panel = NSPanel(contentRect: CGRect(x: -16000, y: -16000, width: 400, height: 250),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let canvas = SelectionScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 250))
        panel.contentView = canvas
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        canvas.scrollerStyle = .legacy
        let zoom = CanvasZoom()
        let image = NSImage(size: CGSize(width: 800, height: 500))
        canvas.display(SelectionCanvas(image: image, zoom: zoom))
        for size in [CGSize(width: 400, height: 250), CGSize(width: 240, height: 150)] {
            panel.setContentSize(size)
            canvas.layoutSubtreeIfNeeded()
            zoom.actualSize()
            canvas.layoutSubtreeIfNeeded()
            zoom.fit()
            canvas.layoutSubtreeIfNeeded()
            guard let document = canvas.documentView else { throw CheckFailure("Missing screenshot.") }
            try check(canvas.documentVisibleRect.insetBy(dx: -0.01, dy: -0.01).contains(document.bounds),
                      "Fit includes all source corners with legacy scrollbars at \(Int(size.width)) points")
        }
    }

    // Native AppKit accessibility segments perform their press action but can return false.
    // Verify the resulting magnification at each call site.
    static func pressZoomSegment(_ id: String, in host: NSView) async throws {
        try await waitUntil(id) {
            host.layoutSubtreeIfNeeded()
            return accessibilityButton(id, in: host) != nil
        }
        _ = accessibilityButton(id, in: host)?.accessibilityPerformPress?()
    }

    private static func checkZoomControls(scroll: NSScrollView, image: NSImage, perPoint: CGFloat, panel: NSPanel, host: NSView) async throws {
        let fit = min(scroll.bounds.width / image.size.width, scroll.bounds.height / image.size.height)
        let cap = max(fit, CanvasZoom.maxZoomPercent / 100 / perPoint)
        func isScale(_ scale: CGFloat) -> Bool { abs(scroll.magnification - scale) < 0.01 }
        try check(isScale(fit), "A newly opened screenshot fits entirely, including after text recognition")
        if let screen = panel.screen, screen.visibleFrame.width >= 1014, screen.visibleFrame.height >= 684 {
            try check(host.fittingSize == CGSize(width: 998, height: 660), "The popup uses its new canvas allowance on a roomy screen")
        }
        try check(abs(scroll.minMagnification - fit) < 0.0001 && abs(scroll.maxMagnification - cap) < 0.0001,
                  "The zoom goes from Fit to \(Int(CanvasZoom.maxZoomPercent))% of the size the screenshot had on screen")
        try await waitUntil("Zoom out greyed out at Fit") { isEnabled("zoomOut", in: host) == false && isEnabled("zoomIn", in: host) == true }
        try await pressZoomSegment("zoomIn", in: host)
        try await waitUntil("zoom-in button") { isScale(fit * 1.25) }
        try check(scroll.hasHorizontalScroller && scroll.hasVerticalScroller, "Manual zoom supports both pan axes")
        try await waitUntil("Zoom out available") { isEnabled("zoomOut", in: host) == true }
        try await pressZoomSegment("zoomOut", in: host)
        try await waitUntil("zoom-out button") { isScale(fit) }
        try check(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller, "Zooming out to Fit goes back to fitting the screenshot")
        // 100% is never below Fit.
        let actual = max(fit, 1 / perPoint)
        try await pressZoomSegment("actualSize", in: host)
        try await waitUntil("actual-size button") { isScale(actual) }
        try check(true, fit > 1 / perPoint ? "The 100% button stays at Fit when 100% is smaller than Fit" : "The 100% button shows the real size")
        // The shortcuts work whatever has keyboard focus, here Copy Preview.
        guard let preview = copyPreview(in: host), panel.makeFirstResponder(preview) else { throw CheckFailure("Copy Preview could not take focus.") }
        for (key, code, expected) in [("=", UInt16(24), actual * 1.25), ("-", UInt16(27), actual)] {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                               context: nil, characters: key, charactersIgnoringModifiers: key,
                                               isARepeat: false, keyCode: code) else { throw CheckFailure("Missing zoom shortcut.") }
            // SwiftUI enables the button for the shortcut on its next update.
            try await waitUntil("the panel handling ⌘" + key) { host.layoutSubtreeIfNeeded(); return panel.performKeyEquivalent(with: event) }
            try await waitUntil("keyboard zoom") { isScale(expected) }
        }
        try check(isScale(actual) && panel.firstResponder === preview,
                  "The zoom buttons and ⌘= / ⌘− shortcuts adjust the displayed screenshot, also while Copy Preview has focus")
        try await pressButton("fitImage", in: host)
        try await waitUntil("Fit") { isScale(fit) }

        // A pinch zooms only while the screenshot has keyboard focus.
        let point = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        try await pinch(Array(repeating: 0.1, count: 5), in: panel, at: point)
        try check(isScale(fit) && !scroll.allowsMagnification && panel.firstResponder === preview,
                  "While Copy Preview has focus, a pinch over the picture does nothing")
        guard let selection = (descendant(of: host) { (_: FragmentSelectionView) in true }) else { throw CheckFailure("Missing selection canvas.") }
        let highlights = selection.highlights
        // The click asks the menu bar panel to make Inkpluck active. These checks have no menu bar panel, so nothing activates.
        nonisolated(unsafe) var clickedWindows: [NSWindow?] = []
        let observer = NotificationCenter.default.addObserver(forName: PanelActivation.screenshotClicked, object: nil, queue: nil) {
            clickedWindows.append($0.object as? NSWindow)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try click(in: panel, at: try margin(of: scroll))
        try check(panel.firstResponder === selection && scroll.allowsMagnification && isScale(fit) && selection.highlights == highlights,
                  "A click beside the picture gives the screenshot keyboard focus without zooming or changing the selection")
        try check(clickedWindows.count == 1 && clickedWindows.first.flatMap { $0 } === panel,
                  "A click in the screenshot area asks the menu bar panel to make Inkpluck active, once")
        try await pinch(Array(repeating: 0.1, count: 40), in: panel, at: point)
        try await waitUntil("pinch to the largest zoom") { isScale(cap) }
        try await waitUntil("Zoom in greyed out at the largest zoom") { isEnabled("zoomIn", in: host) == false }
        try check(true, "A pinch zooms in as far as \(Int(CanvasZoom.maxZoomPercent))% and stops there")
        try await pressZoomSegment("zoomIn", in: host)
        try await Task.sleep(for: .milliseconds(100))
        try check(isScale(cap), "Zoom in does nothing at the largest zoom")
        try await pinch(Array(repeating: -0.1, count: 40), in: panel, at: point)
        try await waitUntil("pinch out to Fit") { isScale(fit) }
        try check(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller,
                  "A pinch out stops at Fit and goes back to fitting the screenshot")
        try await waitUntil("Zoom out greyed out after the pinch") { isEnabled("zoomOut", in: host) == false }
        // One step within the limits multiplies the zoom exactly.
        let expected = min(1.5, cap)
        try await pinch([expected / scroll.magnification - 1], in: panel, at: point)
        try await waitUntil("pinch magnification") { isScale(expected) }
        try check(isScale(expected), "Pinch settles at the requested scale")
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 50, y: 50))
        scroll.reflectScrolledClipView(clip)
        let initial = clip.bounds.origin
        for phase in [CGScrollPhase.began, .changed, .changed, .ended] {
            guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: phase == .ended ? 0 : -16, wheel2: 0, wheel3: 0) else { throw CheckFailure("Missing scroll gesture.") }
            wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            guard let event = NSEvent(cgEvent: wheel) else { throw CheckFailure("Missing native scroll gesture.") }
            scroll.scrollWheel(with: event)
            try await Task.sleep(for: .milliseconds(30))
        }
        try await waitUntil("scroll gesture panned") { abs(clip.bounds.origin.y - initial.y) > 1 }
        try check(isScale(min(1.5, cap)), "Pinches zoom in both directions and two-finger scrolling pans at the same scale")
        let position = clip.bounds.origin
        try await pressButton("toggleTranscript", in: host)
        try await waitUntil("transcript") { descendant(of: host) { (v: NSTextView) in v.accessibilityLabel() == "Extracted text" } != nil }
        try await pressButton("toggleTranscript", in: host)
        try await waitUntil("same image again") {
            host.layoutSubtreeIfNeeded()
            guard let view: NSImageView = descendant(of: host, matching: { $0.image === image }), let canvas = view.enclosingScrollView else { return false }
            let p = canvas.contentView.bounds.origin
            return abs(canvas.magnification - min(1.5, cap)) < 0.01 && abs(p.x - position.x) < 1 && abs(p.y - position.y) < 1
        }
        print("PASS Show Transcript and Show Image retain the screenshot zoom and pan position")
        try await pressButton("fitImage", in: host)
    }

    static func run(model: PanelModel, clipboard: NSPasteboard, result: PanelModel.Result, panel: NSPanel, host: NSView) async throws {
        try checkLegacyFit()
        try await checkPlacement(model: model)
        let ids = model.fragments.map(\.id)
        let spans = model.fragments.map(\.span)
        func surface() -> NSImageView? { descendant(of: host) { $0.image === result.image } }
        try await waitUntil("screenshot and edited Copy Preview") {
            host.layoutSubtreeIfNeeded()
            return surface() != nil && copyPreview(in: host)?.string == "WAY · Key"
        }
        guard let canvas = surface()?.enclosingScrollView else {
            throw CheckFailure("Missing screenshot viewport.")
        }
        try await checkZoomControls(scroll: canvas, image: result.image, perPoint: result.pixelsPerPoint, panel: panel, host: host)
        try check(model.fragments.map(\.id) == ids && model.fragments.map(\.span) == spans &&
                  model.selectionText == "WAY · Key", "Zooming preserves both highlights and the edited preview")
        try await checkClearAndUndo(model: model, clipboard: clipboard, host: host)
        guard let imageView = surface(), let scroll = imageView.enclosingScrollView else { throw CheckFailure("Lost screenshot after Fit.") }

        // Send events into the native magnified document after panning each target into view.
        // These pixel positions come from the fixture independently of OCR geometry.
        try await pressZoomSegment("zoomIn", in: host)
        try await waitUntil("zoomed in") { scroll.hasHorizontalScroller }
        let largest = scroll.maxMagnification
        scroll.setMagnification(largest, centeredAt: CGPoint(x: 240, y: 180))
        func reveal(_ yFromTop: CGFloat) {
            let y = imageView.isFlipped ? yFromTop : imageView.bounds.height - yFromTop
            imageView.scrollToVisible(CGRect(x: 68, y: y - 10, width: 265, height: 20))
            host.layoutSubtreeIfNeeded()
        }
        reveal(269)
        let firstOrigin = scroll.contentView.bounds.origin
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 181, y: 269), to: CGPoint(x: 319, y: 269))
        try await waitUntil("Panel drag of WAY") { model.fragments.map(\.text) == ["WAY"] }
        reveal(69)
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                       modifiers: .command)
        try await waitUntil("Panel Command-drag of KEY") { model.fragments.map(\.text) == ["WAY", "KEY"] }
        try check(abs(scroll.magnification - largest) < 0.01 && abs(scroll.contentView.bounds.origin.y - firstOrigin.y) > 1,
                  "Panel preserves manual zoom and selects exact partial words after a pan")
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAYKEY", label: "Panel")

        try await removeFromContextMenu(1, in: host, model: model, clickBadge: false)
        try check(model.selectionText == "WAY", "Removing the second highlight preserves the first fragment")
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                       modifiers: .command)
        let editor = try await focusPreview(in: host, showing: "WAYKEY")
        editor.insertText(" · Key", replacementRange: NSRange(location: 3, length: 3))
        try await waitUntil("Panel edit") { model.selectionText == "WAY · Key" }
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAY · Key", label: "Panel preview caret")
        try await Task.sleep(for: .milliseconds(50))
        try previewUndo(in: panel)
        try check(editor.string == "WAYKEY" && model.selectionText == "WAYKEY", "Panel ⌘Z restores the editor and model together")
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAYKEY", label: "Panel caret after native Undo")
        try previewUndo(in: panel, redo: true)
        try check(editor.string == "WAY · Key" && model.selectionText == "WAY · Key", "Panel ⇧⌘Z restores edited text")
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAY · Key", label: "Panel caret after native Redo")
        try check(model.fragments.map(\.span) == spans, "Panel edits preserve both original highlight ranges")
        model.editCopyPreview("")
        try await pressButton("clearAllFragments", in: host)
        guard let undo = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                          context: nil, characters: "z", charactersIgnoringModifiers: "z",
                                          isARepeat: false, keyCode: 6) else { throw CheckFailure("No undo key event.") }
        try await waitUntil("Panel ⌘Z shortcut") {
            host.layoutSubtreeIfNeeded()
            return panel.performKeyEquivalent(with: undo)
        }
        try check(model.fragments.map(\.span) == spans && model.selectionText.isEmpty && !model.canCopySelection,
                  "Panel ⌘Z restores both fragments and their intentionally empty preview")
        model.commitFragment(spans[0], additive: false)
        model.commitFragment(spans[1], additive: true)
        model.editCopyPreview("WAYKey")
        try await pressButton("fitImage", in: host)
    }

    private static func checkClearAndUndo(model: PanelModel, clipboard: NSPasteboard, host: NSView) async throws {
        let original = model.fragments
        let text = model.selectionText
        let size = host.fittingSize
        let version = clipboard.changeCount
        model.reportUnmappedAddition()
        try await pressButton("clearAllFragments", in: host)
        try await waitUntil("cleared preview") {
            host.layoutSubtreeIfNeeded()
            return copyPreview(in: host)?.string == ""
        }
        try check(model.fragments.isEmpty && !model.canCopySelection && model.canCopyAll &&
                  model.canUndoClearFragments && model.notice == nil && clipboard.changeCount == version &&
                  host.fittingSize == size,
                  "Clear All clears the preview and highlights without resizing or changing the clipboard")
        try await pressButton("undoClearFragments", in: host)
        let restored = model.fragments
        try check(restored.map(\.id) == original.map(\.id) && restored.map(\.span) == original.map(\.span) &&
                  model.selectionText == text && !model.canUndoClearFragments && clipboard.changeCount == version,
                  "Undo restores every ID, source range, and the exact edited preview in gesture order")
        guard let window = host.window else { throw CheckFailure("Undo lost its window.") }
        window.makeFirstResponder(nil)
        try await waitUntil("restored preview") {
            host.layoutSubtreeIfNeeded()
            return copyPreview(in: host)?.string == text
        }
        try copyShortcut(in: window, clipboard: clipboard, expected: text, label: "Panel after Undo")
    }

    static func transcript(model: PanelModel, clipboard: NSPasteboard, panel: NSPanel, host: NSView) async throws {
        try check(descendant(of: host) { (_: ImageAnalysisOverlayView) in true } == nil,
                  "The panel offers only precise selection on the image")
        guard let popup: NSPopUpButton = descendant(of: host, matching: { _ in true }) else {
            throw CheckFailure("Missing More menu.")
        }
        // SwiftUI populates menu commands when the AppKit popup begins tracking.
        let endTracking = Timer(timeInterval: 0.12, repeats: false) { _ in
            MainActor.assumeIsolated { popup.menu?.cancelTracking() }
        }
        RunLoop.main.add(endTracking, forMode: .eventTracking)
        popup.performClick(nil)
        let items = popup.menu?.items ?? []
        try check(items.contains { $0.title == "Quit" } &&
                  items.allSatisfy { !["Show Transcript", "Show Image", "Verify Selection", "Use Native Live Text"].contains($0.title) },
                  "The More menu keeps app commands and leaves the transcript toggle in the toolbar")
        try await pressButton("toggleTranscript", in: host)
        func textView() -> NSTextView? { descendant(of: host) { !$0.isEditable && $0.accessibilityLabel() == "Extracted text" } }
        try await waitUntil("readable Apple transcript") { textView() != nil }
        guard let view = textView(), !view.string.isEmpty, view.string == model.result?.analysis.transcript else {
            throw CheckFailure("Show Transcript must retain the original Apple recognition.")
        }
        let noWritingTools = NSWritingToolsBehavior.none
        try check(view.writingToolsBehavior == noWritingTools && copyPreview(in: host)?.writingToolsBehavior == noWritingTools,
                  "The transcript and the copy preview don't offer Writing Tools")
        let string = view.string as NSString
        view.selectedRanges = ["KEY", "WAY"].map { NSValue(range: string.range(of: $0)) }
        try await waitUntil("partial transcript selection") { model.selectionText == "KEYWAY" }
        guard panel.makeFirstResponder(view), panel.firstResponder === view else {
            throw CheckFailure("Transcript could not take keyboard focus.")
        }
        try copyShortcut(in: panel, clipboard: clipboard, expected: "KEYWAY", label: "Focused transcript")
        panel.makeFirstResponder(nil)
        // SwiftUI installs the enabled Copy Selection shortcut on the next view update.
        try await Task.sleep(for: .milliseconds(120))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "KEYWAY", label: "Transcript")
        let ranges = model.nativeRanges
        let editor = try await focusPreview(in: host, showing: "KEYWAY")
        editor.insertText(" · ", replacementRange: NSRange(location: 3, length: 0))
        try await waitUntil("edited transcript preview") { model.selectionText == "KEY · WAY" }
        try copyShortcut(in: panel, clipboard: clipboard, expected: "KEY · WAY", label: "Edited transcript preview")
        try await pressButton("clearAllFragments", in: host)
        try check(!model.canCopySelection && model.nativeRanges.isEmpty, "Clear All clears a transcript selection")
        try await pressButton("undoClearFragments", in: host)
        try check(model.nativeRanges == ranges && model.selectionText == "KEY · WAY", "Undo restores transcript ranges and edited copy text")
        model.copy(all: true)
        try check(clipboard.string(forType: .string) == view.string, "Copy All still uses the original Apple transcript")
    }
}
