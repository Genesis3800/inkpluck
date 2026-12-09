import AppKit
import SwiftUI
import VisionKit

@MainActor
enum FullViewChecks {
    static func run(model: PanelModel, clipboard: NSPasteboard, result: PanelModel.Result, compactHost: NSView) async throws {
        let ids = model.fragments.map(\.id)
        let spans = model.fragments.map(\.span)
        let full = NSPanel(contentRect: CGRect(x: -12000, y: -12000, width: 740, height: 700),
                           styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: FullImageView(model: model).environment(\.accessibilityEnabled, true))
        full.contentView = host
        full.isReleasedWhenClosed = false
        full.orderBack(nil)
        defer { full.orderOut(nil) }

        func surface() -> NSImageView? { descendant(of: host) { $0.image === result.image } }
        try await waitUntil("Full View image and the edited Copy Preview") {
            host.layoutSubtreeIfNeeded()
            return surface() != nil && copyPreview(in: host)?.string == "WAY · Key"
        }
        guard let imageView = surface(), let scroll = imageView.enclosingScrollView else {
            throw CheckFailure("Full View must contain the scrollable screenshot.")
        }
        try check(model.fragments.map(\.id) == ids && model.fragments.map(\.span) == spans &&
                  model.selectionText == "WAY · Key", "Opening Full View keeps both source highlights and the edited preview")
        try check(descendant(of: host) { (_: ImageAnalysisOverlayView) in true } == nil,
                  "Full View offers only precise selection on the image")
        try await checkClearAndUndo(model: model, clipboard: clipboard, from: compactHost, to: host,
                                    label: "Compact Clear All and Full View Undo")

        // Send events into the native magnified document after panning each target into view.
        // These pixel positions come from the fixture independently of OCR geometry.
        scroll.setMagnification(3, centeredAt: CGPoint(x: 240, y: 180))
        func reveal(_ yFromTop: CGFloat) {
            let y = imageView.isFlipped ? yFromTop : imageView.bounds.height - yFromTop
            imageView.scrollToVisible(CGRect(x: 68, y: y - 10, width: 265, height: 20))
            host.layoutSubtreeIfNeeded()
        }
        reveal(269)
        let firstOrigin = scroll.contentView.bounds.origin
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 181, y: 269), to: CGPoint(x: 319, y: 269))
        try await waitUntil("Full View drag of WAY") { model.fragments.map(\.text) == ["WAY"] }
        reveal(69)
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                       modifiers: .command)
        try await waitUntil("Full View Command-drag of KEY") { model.fragments.map(\.text) == ["WAY", "KEY"] }
        try check(abs(scroll.magnification - 3) < 0.01 && abs(scroll.contentView.bounds.origin.y - firstOrigin.y) > 1,
                  "Full View preserves manual zoom and selects exact partial words after a pan")
        try copyShortcut(in: full, clipboard: clipboard, expected: "WAYKEY", label: "Full View")

        try await removeFromContextMenu(1, in: host, model: model, clickBadge: false)
        try check(model.selectionText == "WAY", "Removing the second highlight preserves the first fragment")
        try await drag(in: imageView, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                       modifiers: .command)
        let editor = try await focusPreview(in: host, showing: "WAYKEY")
        editor.insertText(" · Key", replacementRange: NSRange(location: 3, length: 3))
        try await waitUntil("Full View edit") { model.selectionText == "WAY · Key" }
        try copyShortcut(in: full, clipboard: clipboard, expected: "WAY · Key", label: "Full View preview caret")
        try await Task.sleep(for: .milliseconds(50))
        try previewUndo(in: full)
        try check(editor.string == "WAYKEY" && model.selectionText == "WAYKEY", "Full View ⌘Z restores the editor and model together")
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        try copyShortcut(in: full, clipboard: clipboard, expected: "WAYKEY", label: "Full View caret after native Undo")
        try previewUndo(in: full, redo: true)
        try check(editor.string == "WAY · Key" && model.selectionText == "WAY · Key", "Full View ⇧⌘Z restores edited text")
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        try copyShortcut(in: full, clipboard: clipboard, expected: "WAY · Key", label: "Full View caret after native Redo")
        try check(model.fragments.map(\.span) == spans, "Full View edits preserve both original highlight ranges")
        try await checkClearAndUndo(model: model, clipboard: clipboard, from: host, to: compactHost,
                                    label: "Full View Clear All and compact Undo")
        model.editCopyPreview("")
        try await pressButton("clearAllFragments", in: host)
        guard let undo = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: full.windowNumber,
                                          context: nil, characters: "z", charactersIgnoringModifiers: "z",
                                          isARepeat: false, keyCode: 6) else { throw CheckFailure("No undo key event.") }
        try await waitUntil("Full View ⌘Z shortcut") {
            host.layoutSubtreeIfNeeded()
            return full.performKeyEquivalent(with: undo)
        }
        try check(model.fragments.map(\.span) == spans && model.selectionText.isEmpty && !model.canCopySelection,
                  "Full View ⌘Z restores both fragments and their intentionally empty preview")
        model.commitFragment(spans[0], additive: false)
        model.commitFragment(spans[1], additive: true)
        model.editCopyPreview("WAYKey")
    }

    private static func checkClearAndUndo(model: PanelModel, clipboard: NSPasteboard, from source: NSView,
                                          to destination: NSView, label: String) async throws {
        let original = model.fragments
        let text = model.selectionText
        let size = source.fittingSize
        let version = clipboard.changeCount
        model.reportUnmappedAddition()
        try await pressButton("clearAllFragments", in: source)
        try await waitUntil("cleared preview") {
            source.layoutSubtreeIfNeeded()
            return copyPreview(in: source)?.string == ""
        }
        try check(model.fragments.isEmpty && !model.canCopySelection && model.canCopyAll &&
                  model.canUndoClearFragments && model.notice == nil && clipboard.changeCount == version &&
                  source.fittingSize == size,
                  "\(label) clears the preview and highlights without resizing or changing the clipboard")
        try await pressButton("undoClearFragments", in: destination)
        let restored = model.fragments
        try check(restored.map(\.id) == original.map(\.id) && restored.map(\.span) == original.map(\.span) &&
                  model.selectionText == text && !model.canUndoClearFragments && clipboard.changeCount == version,
                  "\(label) restores every ID, source range, and the exact edited preview in gesture order")
        guard let window = destination.window else { throw CheckFailure("Undo lost its window.") }
        window.makeFirstResponder(nil)
        try await waitUntil("restored preview") {
            destination.layoutSubtreeIfNeeded()
            return copyPreview(in: destination)?.string == text
        }
        try copyShortcut(in: window, clipboard: clipboard, expected: text, label: label)
    }

    static func transcript(model: PanelModel, clipboard: NSPasteboard, panel: NSPanel, host: NSView) async throws {
        try check(descendant(of: host) { (_: ImageAnalysisOverlayView) in true } == nil,
                  "Compact view offers only precise selection on the image")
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
        try check(items.allSatisfy { $0.title != "Verify Selection" && $0.title != "Use Native Live Text" },
                  "The More menu has neither retired screenshot-selection command")
        guard let item = items.first(where: { $0.title == "Show Transcript" }), let action = item.action,
              NSApp.sendAction(action, to: item.target, from: item) else {
            throw CheckFailure("Show Transcript menu command could not be invoked.")
        }
        func textView() -> NSTextView? { descendant(of: host) { !$0.isEditable && $0.accessibilityLabel() == "Extracted text" } }
        try await waitUntil("readable Apple transcript") { textView() != nil }
        guard let view = textView(), !view.string.isEmpty, view.string == model.result?.analysis.transcript else {
            throw CheckFailure("Show Transcript must retain the original Apple recognition.")
        }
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
