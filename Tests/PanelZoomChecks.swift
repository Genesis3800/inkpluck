import AppKit
import SwiftUI
import VisionKit

/// AppKit schedules trackpad scrolling against the window's screen, even in an off-screen test.
final class GestureTestPanel: NSPanel {
    override var screen: NSScreen? { super.screen ?? NSScreen.main }
    /// Counted instead of handled, since a borderless panel's own handling would sound the alert.
    private(set) var cancelRequests = 0
    override func cancelOperation(_ sender: Any?) { cancelRequests += 1 }
}

private final class PinchEvent: NSEvent {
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

    private static func checkZoomControls(scroll: NSScrollView, image: NSImage, panel: NSPanel, host: NSView) async throws {
        let fit = min(scroll.bounds.width / image.size.width, scroll.bounds.height / image.size.height)
        func isScale(_ scale: CGFloat) -> Bool { abs(scroll.magnification - scale) < 0.01 }
        try check(isScale(fit), "A newly opened screenshot fits entirely, including after text recognition")
        if let screen = panel.screen, screen.visibleFrame.width >= 1014, screen.visibleFrame.height >= 684 {
            try check(host.fittingSize == CGSize(width: 998, height: 660), "The popup uses its new canvas allowance on a roomy screen")
        }
        try await pressZoomSegment("zoomIn", in: host)
        try await waitUntil("zoom-in button") { isScale(fit * 1.25) }
        try check(scroll.hasHorizontalScroller && scroll.hasVerticalScroller, "Manual zoom supports both pan axes")
        try await pressZoomSegment("zoomOut", in: host)
        try await waitUntil("zoom-out button") { isScale(fit) }
        try await pressZoomSegment("actualSize", in: host)
        try await waitUntil("actual-size button") { isScale(1) }
        for (key, code, expected) in [("=", UInt16(24), CGFloat(1.25)), ("-", UInt16(27), CGFloat(1))] {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                               context: nil, characters: key, charactersIgnoringModifiers: key,
                                               isARepeat: false, keyCode: code) else { throw CheckFailure("Missing zoom shortcut.") }
            guard panel.performKeyEquivalent(with: event) else { throw CheckFailure("The panel did not handle ⌘" + key) }
            try await waitUntil("keyboard zoom") { isScale(expected) }
        }
        try check(isScale(1), "The zoom buttons and ⌘= / ⌘− shortcuts adjust the displayed screenshot")
        let point = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        for (amount, expected) in [(CGFloat(1), CGFloat(2)), (-0.25, 1.5)] {
            for phase in [NSEvent.Phase.began, .changed, .ended] {
                scroll.magnify(with: PinchEvent(phase, in: panel, at: point, amount: phase == .changed ? amount : 0))
                try await Task.sleep(for: .milliseconds(30))
            }
            try await waitUntil("pinch magnification") { isScale(expected) }
            // Let AppKit finish its gesture animation before beginning the next gesture.
            try await Task.sleep(for: .milliseconds(250))
            try check(isScale(expected), "Pinch settles at the requested scale")
        }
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
        try check(isScale(1.5), "Pinches zoom in both directions and two-finger scrolling pans at the same scale")
        let position = clip.bounds.origin
        try await pressButton("toggleTranscript", in: host)
        try await waitUntil("transcript") { descendant(of: host) { (v: NSTextView) in v.accessibilityLabel() == "Extracted text" } != nil }
        try await pressButton("toggleTranscript", in: host)
        try await waitUntil("same image again") {
            host.layoutSubtreeIfNeeded()
            guard let view: NSImageView = descendant(of: host, matching: { $0.image === image }), let canvas = view.enclosingScrollView else { return false }
            let p = canvas.contentView.bounds.origin
            return abs(canvas.magnification - 1.5) < 0.01 && abs(p.x - position.x) < 1 && abs(p.y - position.y) < 1
        }
        print("PASS Show Transcript and Show Image retain the screenshot zoom and pan position")
        try await pressButton("fitImage", in: host)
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
        try check(canvas.allowsMagnification, "The panel enables native pinch at Fit")
        try await checkZoomControls(scroll: canvas, image: result.image, panel: panel, host: host)
        try check(model.fragments.map(\.id) == ids && model.fragments.map(\.span) == spans &&
                  model.selectionText == "WAY · Key", "Zooming preserves both highlights and the edited preview")
        try await checkClearAndUndo(model: model, clipboard: clipboard, host: host)
        guard let imageView = surface(), let scroll = imageView.enclosingScrollView else { throw CheckFailure("Lost screenshot after Fit.") }

        // Send events into the native magnified document after panning each target into view.
        // These pixel positions come from the fixture independently of OCR geometry.
        try await pressZoomSegment("actualSize", in: host)
        scroll.setMagnification(3, centeredAt: CGPoint(x: 240, y: 180))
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
        try check(abs(scroll.magnification - 3) < 0.01 && abs(scroll.contentView.bounds.origin.y - firstOrigin.y) > 1,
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
