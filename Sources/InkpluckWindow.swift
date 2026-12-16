import AppKit

final class InkpluckWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard attachedSheet == nil,
              event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        if event.characters?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        // The usual shortcuts of a text field, as in the clipboard window.
        if let editor = firstResponder as? NSTextView, editor.isEditable {
            switch event.characters?.lowercased() {
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "v": editor.paste(nil)
            case "x": editor.cut(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
