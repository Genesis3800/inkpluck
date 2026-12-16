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

    /// How a picture opens: whole, with room around it, and never larger than it was on screen.
    static func openingScale(of image: NSImage, perPoint: CGFloat, in scroll: NSScrollView) -> CGFloat {
        min(1 / perPoint, (scroll.bounds.width - 48) / image.size.width, (scroll.bounds.height - 48) / image.size.height)
    }

    /// The zoom's number is also a button, which goes back and forth between the picture's real size and fitting it in the pane.
    static func pressZoomNumber(_ name: String, in host: NSView) async throws {
        try await waitUntil("the number to offer \(name)") {
            host.layoutSubtreeIfNeeded()
            return accessibilityButton("actualSize", in: host)?.accessibilityLabel?() == name
        }
        try await pressButton("actualSize", in: host)
    }

    private static func checkZoomControls(scroll: NSScrollView, image: NSImage, perPoint: CGFloat, panel: NSPanel, host: NSView) async throws {
        let fit = openingScale(of: image, perPoint: perPoint, in: scroll)
        let cap = CanvasZoom.maxZoomPercent / 100 / perPoint
        func isScale(_ scale: CGFloat) -> Bool { abs(scroll.magnification - scale) < 0.01 }
        try check(isScale(fit), "A newly opened screenshot fits entirely, including after text recognition")
        try check(scroll.bounds.size == CGSize(width: 831, height: 466), "The picture has the reader's whole width, and all its height above the tools")
        try check(abs(scroll.minMagnification - fit) < 0.0001 && abs(scroll.maxMagnification - cap) < 0.0001,
                  "The zoom goes from Fit to \(Int(CanvasZoom.maxZoomPercent))% of the size the screenshot had on screen")
        try await waitUntil("Zoom out greyed out at Fit") { isEnabled("zoomOut", in: host) == false && isEnabled("zoomIn", in: host) == true }
        try await pressButton("zoomIn", in: host)
        try await waitUntil("zoom-in button") { isScale(fit * 1.25) }
        try check(scroll.hasHorizontalScroller && scroll.hasVerticalScroller, "Manual zoom supports both pan axes")
        try await waitUntil("Zoom out available") { isEnabled("zoomOut", in: host) == true }
        try await pressButton("zoomOut", in: host)
        try await waitUntil("zoom-out button") { isScale(fit) }
        try check(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller, "Zooming out to Fit goes back to fitting the screenshot")
        let actual = 1 / perPoint
        try await pressZoomNumber("Actual size", in: host)
        try await waitUntil("actual-size button") { isScale(actual) && scroll.hasVerticalScroller }
        try check(true, "The zoom's number shows the real size")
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
        try await pressZoomNumber("Fit in the pane", in: host)
        try await waitUntil("Fit") { isScale(fit) && !scroll.hasVerticalScroller }

        // A pinch zooms only while the screenshot has keyboard focus.
        let point = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        try await pinch(Array(repeating: 0.1, count: 5), in: panel, at: point)
        try check(isScale(fit) && !scroll.allowsMagnification && panel.firstResponder === preview,
                  "While Copy Preview has focus, a pinch over the picture does nothing")
        guard let selection = (descendant(of: host) { (_: FragmentSelectionView) in true }) else { throw CheckFailure("Missing selection canvas.") }
        let highlights = selection.highlights
        // The click asks the clipboard window to make Inkpluck active. The reader on its own has none, so nothing activates.
        nonisolated(unsafe) var clickedWindows: [NSWindow?] = []
        let observer = NotificationCenter.default.addObserver(forName: PanelActivation.screenshotClicked, object: nil, queue: nil) {
            clickedWindows.append($0.object as? NSWindow)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try click(in: panel, at: try margin(of: scroll))
        try check(panel.firstResponder === selection && scroll.allowsMagnification && isScale(fit) && selection.highlights == highlights,
                  "A click beside the picture gives the screenshot keyboard focus without zooming or changing the selection")
        try check(clickedWindows.count == 1 && clickedWindows.first.flatMap { $0 } === panel,
                  "A click in the screenshot area asks the clipboard window to make Inkpluck active, once")
        try await pinch(Array(repeating: 0.1, count: 40), in: panel, at: point)
        try await waitUntil("pinch to the largest zoom") { isScale(cap) }
        try await waitUntil("Zoom in greyed out at the largest zoom") { isEnabled("zoomIn", in: host) == false }
        try check(true, "A pinch zooms in as far as \(Int(CanvasZoom.maxZoomPercent))% and stops there")
        _ = accessibilityButton("zoomIn", in: host)?.accessibilityPerformPress?()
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
        clip.scroll(to: CGPoint(x: 50, y: 20))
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
        try await pressZoomNumber("Fit in the pane", in: host)
    }

    static func run(model: PanelModel, clipboard: NSPasteboard, result: PanelModel.Result, panel: NSPanel, host: NSView) async throws {
        try checkLegacyFit()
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
        try await pressButton("zoomIn", in: host)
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
        try await pressZoomNumber("Fit in the pane", in: host)
    }

    private static func checkClearAndUndo(model: PanelModel, clipboard: NSPasteboard, host: NSView) async throws {
        let original = model.fragments
        let text = model.selectionText
        guard let canvas: FragmentSelectionView = descendant(of: host, matching: { _ in true }), let picture = canvas.enclosingScrollView else {
            throw CheckFailure("Missing selection canvas.")
        }
        let frame = picture.convert(picture.bounds, to: host)
        let version = clipboard.changeCount
        model.reportUnmappedAddition()
        try await pressButton("clearAllFragments", in: host)
        try await waitUntil("cleared preview") {
            host.layoutSubtreeIfNeeded()
            return copyPreview(in: host)?.string == model.result?.analysis.transcript
        }
        try check(model.fragments.isEmpty && !model.canCopySelection && model.canCopyAll &&
                  model.canUndoClearFragments && model.notice == nil && clipboard.changeCount == version &&
                  canvas.highlights.isEmpty && picture.convert(picture.bounds, to: host) == frame,
                  "Clear clears the highlights and goes back to all of the text, without resizing or changing the clipboard")
        try await pressButton("undoClearFragments", in: host)
        let restored = model.fragments
        try check(restored.map(\.id) == original.map(\.id) && restored.map(\.span) == original.map(\.span) &&
                  model.selectionText == text && !model.canUndoClearFragments && clipboard.changeCount == version,
                  "Undo restores every ID, source range, and the exact edited preview in gesture order")
        guard let window = host.window else { throw CheckFailure("Undo lost its window.") }
        window.makeFirstResponder(canvas)
        try await waitUntil("restored preview") {
            host.layoutSubtreeIfNeeded()
            return copyPreview(in: host)?.string == text && !canvas.highlights.isEmpty
        }
        try copyShortcut(in: window, clipboard: clipboard, expected: text, label: "Panel after Undo")
    }

    static func transcript(model: PanelModel, clipboard: NSPasteboard, panel: NSPanel, host: NSView) async throws {
        try check(descendant(of: host) { (_: ImageAnalysisOverlayView) in true } == nil,
                  "The panel offers only precise selection on the image")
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
