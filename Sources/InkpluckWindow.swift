import AppKit

final class InkpluckWindow: NSWindow {
    var copyTableAtCaret: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard attachedSheet == nil,
              event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        if event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        // Accessory apps may have no Edit menu to dispatch standard field-editor commands.
        if let editor = firstResponder as? NSTextView, editor.isEditable {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": editor.selectAll(nil)
            case "c":
                if editor.selectedRange().length == 0 && copyTableAtCaret?() == true { return true }
                editor.copy(nil)
            case "v": editor.paste(nil)
            case "x": editor.cut(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
