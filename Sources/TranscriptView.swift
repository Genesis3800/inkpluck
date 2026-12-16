import AppKit
import Carbon.HIToolbox
import SwiftUI

/// All of the picture's text in place of the picture, to read and to select from.
struct TranscriptView: NSViewRepresentable {
    let text: String
    let restoredRanges: [NSRange]
    let copySelection: () -> Void
    let keyboard: CanvasKeyboard?
    let selectionChanged: (String, [NSRange]) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var changed: (String, [NSRange]) -> Void
        init(_ changed: @escaping (String, [NSRange]) -> Void) { self.changed = changed }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let string = view.string as NSString
            let ranges = view.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
            changed(ranges.map(string.substring(with:)).joined(), ranges)
        }
    }

    final class TextView: NSTextView {
        var copySelection: () -> Void = {}
        var keyboard: CanvasKeyboard?

        override func copy(_ sender: Any?) { copySelection() }

        override func keyDown(with event: NSEvent) {
            let key: ClipboardModel.Key? = switch Int(event.keyCode) {
            case kVK_Escape: .escape
            case kVK_Tab: .tab
            case kVK_Return, kVK_ANSI_KeypadEnter: .enter
            default: nil
            }
            if let key, keyboard?.press(key) == true { return }
            if event.modifierFlags.contains(.function) { super.keyDown(with: event) } else { nextResponder?.keyDown(with: event) }
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); keyboard?.move(to: self) }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { keyboard?.changed(true, false) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { keyboard?.changed(false, false) }
            return accepted
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self,
                  event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else {
                return super.performKeyEquivalent(with: event)
            }
            switch event.characters?.lowercased() {
            case "c": copySelection()
            case "a": selectAll(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selectionChanged) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        guard let view = scroll.documentView as? TextView else { return scroll }
        view.drawsBackground = false
        view.isEditable = false
        view.isRichText = false
        // Writing Tools can send text off the Mac. Everything here stays on it.
        view.writingToolsBehavior = .none
        view.font = .systemFont(ofSize: 14)
        view.textContainerInset = NSSize(width: 18, height: 16)
        view.setAccessibilityLabel("Extracted text")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextView else { return }
        context.coordinator.changed = selectionChanged
        view.copySelection = copySelection
        view.keyboard = keyboard
        keyboard?.move(to: view)
        let selected = view.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        if view.string != text || selected != restoredRanges {
            // A restored selection must not be reported as a new one.
            view.delegate = nil
            if view.string != text { view.string = text }
            let ranges = validSelectionRanges(restoredRanges, in: text)
            view.selectedRanges = ranges.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : ranges.map(NSValue.init(range:))
            if let first = ranges.first { view.scrollRangeToVisible(first) }
        }
        view.delegate = context.coordinator
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let view = scroll.documentView as? TextView else { return }
        view.delegate = nil
        view.keyboard = nil
    }
}
