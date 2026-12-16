import AppKit
import SwiftUI

/// Edits the copy preview with a native insertion point and text undo.
struct CopyPreviewField: View {
    let model: PanelModel
    @Binding var focused: Bool

    var body: some View {
        let text = model.selectionText
        let editable = model.canEditCopyPreview
        let source = PreviewSource(model)
        ZStack(alignment: .topLeading) {
            PreviewEditor(text: text, editable: editable, source: source, model: model, focused: $focused)
            if text.isEmpty {
                Text(editable ? "Enter text to copy" : "Select text in the image")
                    .foregroundStyle(PanelPalette.secondaryText).padding(.leading, 8).padding(.top, 6)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(height: 60)
        .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(focused && editable ? AnyShapeStyle(.tint) : AnyShapeStyle(PanelPalette.fieldBorder),
                              lineWidth: focused && editable ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

/// The text box under the picture: all of the picture's text to read and select from, or the picked words to correct.
struct ReaderTextBox: View {
    let reader: PanelModel
    let actions: ReaderTextActions
    @Binding var focused: Bool

    var body: some View {
        let text = reader.boxText
        let editable = reader.picked == .words && reader.canEditCopyPreview
        PreviewEditor(text: text, editable: editable, source: PreviewSource(reader), model: reader, actions: actions, focused: $focused)
            .overlay(alignment: .topLeading) {
                if reader.picked == .words, text.isEmpty {
                    Text("Enter text to copy").foregroundStyle(Glass.quietInk).padding(.leading, 12).padding(.top, 9)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .modifier(ReaderBox(isEditing: focused && editable))
    }
}

/// What the reader's text box leaves to the pane.
struct ReaderTextActions {
    /// ⌘C with nothing selected in the box.
    let copyAll: () -> Void
    /// Esc.
    let stepBack: () -> Void
    let drag: TextDrag
}

/// The frame of the text box and of the cells that take its place.
struct ReaderBox: ViewModifier {
    var isEditing: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Glass.field)
            .clipShape(shape)
            .overlay { shape.strokeBorder(isEditing ? AnyShapeStyle(.tint) : AnyShapeStyle(Glass.fieldLine)).allowsHitTesting(false) }
            .overlay {
                if isEditing { shape.inset(by: -1.5).stroke(.tint.opacity(0.24), lineWidth: 3).allowsHitTesting(false) }
            }
            .frame(height: 84)
    }
}

private struct PreviewSource: Equatable {
    let image: ObjectIdentifier?
    let mode: ResultViewMode
    let fragmentIDs: [UUID]
    let joinedDrags: [Int]
    let ranges: [NSRange]

    @MainActor init(_ model: PanelModel) {
        image = model.result.map { ObjectIdentifier($0.image) }
        mode = model.mode
        fragmentIDs = model.fragments.map(\.id)
        joinedDrags = model.previewJoinDrags
        ranges = model.nativeRanges
    }
}

private struct PreviewEditor: NSViewRepresentable {
    let text: String
    let editable: Bool
    let source: PreviewSource
    let model: PanelModel
    /// Only the reader's box has them. It also shows all of the picture's text while no words are picked.
    var actions: ReaderTextActions?
    @Binding var focused: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PreviewTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? PreviewTextView else { return scroll }
        view.drawsBackground = false
        view.isRichText = false
        // Register each native edit together with its fragment boundaries on the local undo stack.
        view.allowsUndo = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        // Writing Tools can send text off the Mac. Everything here stays on it.
        view.writingToolsBehavior = .none
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .textColor
        view.textContainerInset = NSSize(width: 8, height: 6)
        if actions != nil {
            // A wide scroller would run into the box's round corners.
            scroll.scrollerStyle = .overlay
            scroll.scrollerInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 2)
            let lines = NSMutableParagraphStyle()
            lines.lineSpacing = 3
            view.defaultParagraphStyle = lines
            view.typingAttributes[.paragraphStyle] = lines
            view.textContainerInset = NSSize(width: 12, height: 9)
        }
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityIdentifier("copyPreviewField")
        view.setAccessibilityLabel("Copy Preview")
        view.setAccessibilityHelp("Edit the text to copy. Command-C copies your selected text or the whole preview.")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? PreviewTextView else { return }
        view.model = model
        view.actions = actions
        view.focusChanged = { focused = $0 }
        view.synchronize(text, source: source)
        view.isEditable = editable
        view.isSelectable = editable || actions != nil
        if actions != nil { view.setAccessibilityLabel(editable ? "Selected text" : "All of the text") }
        if !view.isSelectable, let window = view.window, window.firstResponder === view {
            window.makeFirstResponder(nil)
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        guard let view = scroll.documentView as? PreviewTextView else { return }
        view.model = nil
        view.actions = nil
        view.focusChanged = nil
    }
}

private final class PreviewTextView: NSTextView {
    weak var model: PanelModel?
    var actions: ReaderTextActions?
    var source: PreviewSource?
    var focusChanged: ((Bool) -> Void)?
    private let textUndo: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        manager.levelsOfUndo = 100
        return manager
    }()
    // AppKit registers private character-range undo records even with allowsUndo disabled.
    // Keep them off the stack that restores both the string and its fragment boundaries.
    override var undoManager: UndoManager? { nil }
    private var synchronizedText = ""
    private var editRange: NSRange?
    private var previousSelection = NSRange(location: 0, length: 0)

    /// Returns true if the editor kept its caret: nothing changed, or only the selection behind the same text did.
    @discardableResult
    func synchronize(_ text: String, source: PreviewSource) -> Bool {
        guard source != self.source || !synchronizedText.utf8.elementsEqual(text.utf8) ||
                !string.utf8.elementsEqual(text.utf8) else { return true }
        // Saved ranges or pieces can be restored behind the same text while someone types. On the same image and view the
        // caret stays. Undo stays only if the pieces are the same, since each undo step restores their boundaries.
        let keepsCaret = self.source.map { $0.image == source.image && $0.mode == source.mode } == true &&
            string.utf8.elementsEqual(text.utf8)
        if !keepsCaret || self.source?.fragmentIDs != source.fragmentIDs || self.source?.joinedDrags != source.joinedDrags {
            textUndo.removeAllActions()
        }
        self.source = source
        synchronizedText = text
        editRange = nil
        guard !keepsCaret else { return true }
        string = text
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollRangeToVisible(selectedRange())
        return false
    }

    private func text(of model: PanelModel) -> String { actions == nil ? model.selectionText : model.boxText }

    // The current image or selection can change before SwiftUI refreshes this editor.
    private func hasCurrentSource() -> Bool {
        guard let model, model.canEditCopyPreview,
              source == PreviewSource(model), synchronizedText.utf8.elementsEqual(text(of: model).utf8) else {
            guard let model else { return false }
            // Typing carries on if only the selection behind the same text changed.
            return synchronize(text(of: model), source: PreviewSource(model)) && model.canEditCopyPreview
        }
        return true
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard hasCurrentSource(), super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else {
            return false
        }
        editRange = affectedCharRange
        previousSelection = selectedRange()
        return true
    }

    override func didChangeText() {
        super.didChangeText()
        guard let model, hasCurrentSource() else { return }
        defer { editRange = nil }
        guard !string.utf8.elementsEqual(synchronizedText.utf8) else { return }
        recordUndo(model, selection: previousSelection)
        model.editCopyPreview(string, replacing: editRange)
        synchronizedText = model.selectionText
    }

    private func recordUndo(_ model: PanelModel, selection: NSRange) {
        let snapshot = model.previewSnapshot
        // AppKit supplies one committed edit per didChangeText, even in an accessory window
        // without the event grouping of a document-based Edit menu.
        let beginsGroup = !textUndo.isUndoing && !textUndo.isRedoing
        if beginsGroup { textUndo.beginUndoGrouping() }
        defer { if beginsGroup { textUndo.endUndoGrouping() } }
        textUndo.registerUndo(withTarget: self) { view in
            guard view.hasCurrentSource() else { return }
            view.recordUndo(model, selection: view.selectedRange())
            model.restorePreview(snapshot)
            view.synchronizedText = model.selectionText
            view.string = view.synchronizedText
            view.setSelectedRange(selection)
            view.scrollRangeToVisible(view.selectedRange())
        }
        textUndo.setActionName(String(localized: "Edit Copy Preview"))
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            if isEditable && hasCurrentSource() { model?.beginTextInteraction() }
            focusChanged?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged?(false) }
        return resigned
    }

    override func copy(_ sender: Any?) {
        guard let model, isEditable ? hasCurrentSource() : string == text(of: model) else { return }
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        if !ranges.isEmpty {
            let text = string as NSString
            model.copyPreviewText(ranges.map(text.substring(with:)).joined())
        } else if let actions {
            actions.copyAll()
        } else {
            model.copy(all: false)
        }
    }

    /// Typing goes to the search while there is nothing to correct.
    override func keyDown(with event: NSEvent) {
        if isEditable { super.keyDown(with: event) } else { nextResponder?.keyDown(with: event) }
    }

    override func doCommand(by selector: Selector) {
        // Esc would otherwise offer words to complete the one being typed.
        if selector == #selector(cancelOperation(_:)), let actions { actions.stepBack() } else { super.doCommand(by: selector) }
    }

    override func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        super.draggingSession(session, willBeginAt: screenPoint)
        actions?.drag.started()
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        super.draggingSession(session, endedAt: screenPoint, operation: operation)
        actions?.drag.ended(with: operation, at: screenPoint, from: window)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let window else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        // In the clipboard window the box answers only for itself: ⌘C elsewhere may mean a row of the list.
        if flags == .command && key == "c", actions == nil || window.firstResponder === self {
            if let editor = window.firstResponder as? NSTextView {
                editor.copy(nil)
            } else if model?.canCopySelection == true {
                model?.copy(all: false)
            } else {
                return super.performKeyEquivalent(with: event)
            }
            return true
        }
        if flags == .command && key == "z", let model, model.canUndoClearFragments, !model.hasSelection {
            // A Clear button can leave its just-disabled editor as the responder until the redraw.
            if let editor = window.firstResponder as? NSTextView, editor !== self && editor.isEditable {
                return super.performKeyEquivalent(with: event)
            }
            model.undoClearFragments()
            return true
        }
        if flags == .command && key == "z", let model, model.canUndoJoinedLines {
            if let editor = window.firstResponder as? NSTextView, editor !== self && editor.isEditable {
                return super.performKeyEquivalent(with: event)
            }
            model.undoJoinedLines()
            return true
        }
        guard isEditable, window.firstResponder === self, hasCurrentSource() else { return super.performKeyEquivalent(with: event) }
        switch (flags, key) {
        case (.command, "z") where textUndo.canUndo: textUndo.undo()
        case ([.command, .shift], "z") where textUndo.canRedo: textUndo.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}
