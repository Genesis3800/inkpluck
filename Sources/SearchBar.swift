import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The search field, with a button that clears it and one for the side pane. The rows scroll under it.
struct SearchBar: View {
    let model: ClipboardModel
    let paneEdge: HorizontalEdge
    @Binding var holdsCommand: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).frame(width: 16)
                .accessibilityHidden(true)
            SearchField(model: model, holdsCommand: $holdsCommand)
            HStack(spacing: 0) {
                if !model.query.isEmpty {
                    SymbolButton(symbol: "xmark", name: "Clear search", symbolSize: 11) { model.query = "" }
                }
                SymbolButton(symbol: paneEdge == .trailing ? "sidebar.right" : "sidebar.left", name: "Show or hide the side pane",
                             isOn: model.shown != nil, action: model.togglePane)
            }
        }
        .padding(.leading, 12).padding(.trailing, 5)
        .frame(height: 36)
        .background(Glass.button, in: Capsule())
    }
}

/// All, Text and Images, during a search.
struct SearchTabs: View {
    let model: ClipboardModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ClipboardModel.Filter.allCases, id: \.self) { filter in
                Button(name(of: filter)) { model.filter = filter }
                    .buttonStyle(PanelButtonStyle(kind: model.filter == filter ? .second : .quiet, small: true))
                    .accessibilityAddTraits(model.filter == filter ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private func name(of filter: ClipboardModel.Filter) -> LocalizedStringKey {
        switch filter {
        case .all: "All"
        case .text: "Text"
        case .images: "Images"
        }
    }
}

/// AppKit's text field, because the window's own keys have to be seen before the text does something with them.
struct SearchField: NSViewRepresentable {
    let model: ClipboardModel
    @Binding var holdsCommand: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> SearchTextField {
        let field = SearchTextField(model)
        field.delegate = context.coordinator
        // The keyboard can move while a view is being updated.
        field.editor.commandChanged = { isHeld in Task { holdsCommand = isHeld } }
        return field
    }

    func updateNSView(_ field: SearchTextField, context: Context) {
        field.textColor = NSColor(Glass.ink.resolve(in: context.environment))
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [
            .font: SearchTextField.textFont, .foregroundColor: NSColor(Glass.quietInk.resolve(in: context.environment))
        ])
        if field.stringValue != model.query { field.stringValue = model.query }
        field.keyboard = .init(isOpen: model.isOpen, isInReader: model.readerHasKeyboard, showsCells: model.reader.picked == .cells,
                               shown: model.shown, editing: model.editing)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        private let model: ClipboardModel

        init(_ model: ClipboardModel) { self.model = model }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.query = field.stringValue
        }
    }
}

final class SearchTextField: NSTextField {
    static let textFont = NSFont.systemFont(ofSize: 14)

    /// What can take the keyboard away from the search. Whenever it changes, the search takes the keyboard back if it may.
    struct Keyboard: Equatable {
        var isOpen = false
        var isInReader = false
        /// Cells take the place of the text box, or the box theirs. What goes had the keyboard if the user was typing there.
        var showsCells = false
        var shown: UUID?
        var editing: UUID?
    }

    var keyboard = Keyboard() { didSet { if keyboard != oldValue, !wentToWords(from: oldValue) { takeKeyboard() } } }
    private let model: ClipboardModel
    fileprivate let editor = SearchEditor()

    override class var cellClass: AnyClass? {
        get { SearchCell.self }
        set {}
    }

    init(_ model: ClipboardModel) {
        self.model = model
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = Self.textFont
        cell?.isScrollable = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        cell?.setAccessibilityLabel("Search")
        editor.press = { [weak self] in self?.press($0, isRepeat: $1) ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? ClipboardPanel)?.searchField = self
        takeKeyboard()
    }

    /// A click in the words below the picture takes the keyboard from the picture, but not for the search.
    private func wentToWords(from old: Keyboard) -> Bool {
        var old = old
        old.isInReader = keyboard.isInReader
        return old == keyboard && window?.firstResponder is NSTextView && !(window?.firstResponder is TranscriptView.TextView)
    }

    private func takeKeyboard() {
        guard keyboard.isOpen, !keyboard.isInReader, keyboard.editing == nil, currentEditor() == nil,
              window?.makeFirstResponder(self) == true else { return }
        currentEditor()?.selectedRange = NSRange(location: (stringValue as NSString).length, length: 0)
    }

    /// Returns whether the window used the key, so it never reaches the text.
    private func press(_ key: ClipboardModel.Key, isRepeat: Bool) -> Bool {
        // While a search is being typed, Option-Delete removes its last word as anywhere else.
        if key == .delete, !model.query.isEmpty, !model.isChoosing { return false }
        // A key held to delete words goes on after the last one. Held, Space would open and close the pane in turn.
        if isRepeat, key == .delete || key == .pin || (key == .space && model.isChoosing) { return true }
        // Option-P would type a letter such as π. With nothing to copy or no picture to go to, Return and Tab would select
        // what was typed.
        return model.press(key) || key == .pin || key == .enter || (key == .tab && !NSApp.isFullKeyboardAccessEnabled)
    }

    /// Command-1 to 9 work wherever the keyboard is. Command-C copies the row, unless some of the search's own text is selected.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch ClipboardModel.Key(event) {
        case .number(let number)?: model.press(.number(number)) || super.performKeyEquivalent(with: event)
        default: edit(event) || super.performKeyEquivalent(with: event)
        }
    }

    /// The usual shortcuts of a text field. Inkpluck's Edit menu has them too, but it hasn't been tried whether ⌘X and ⌘V reach it
    /// while another app is active. So this field, the reader and the text pane handle them themselves.
    private func edit(_ event: NSEvent) -> Bool {
        guard let editor = currentEditor(),
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
        switch event.characters?.lowercased() {
        case "a": editor.selectAll(nil)
        case "c" where editor.selectedRange.length > 0: editor.copy(nil)
        case "v": editor.paste(nil)
        case "x": editor.cut(nil)
        default: return false
        }
        return true
    }
}

private final class SearchCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? { (controlView as? SearchTextField)?.editor }
}

/// The text view the search is typed in. It searches for exactly what was typed, so nothing corrects it.
private final class SearchEditor: NSTextView {
    var press: (ClipboardModel.Key, _ isRepeat: Bool) -> Bool = { _, _ in false }
    var commandChanged: (Bool) -> Void = { _ in }

    convenience init() {
        self.init(frame: .zero)
        isFieldEditor = true
        isRichText = false
        isContinuousSpellCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        inlinePredictionType = .no
        writingToolsBehavior = .none
    }

    override func keyDown(with event: NSEvent) {
        // An input method that is composing text keeps its keys.
        if !hasMarkedText(), let key = ClipboardModel.Key(event), press(key, event.isARepeat) { return }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        commandChanged(event.modifierFlags.contains(.command))
        super.flagsChanged(with: event)
    }

    /// The key can be let go elsewhere, as after a Command-click in the picture.
    override func resignFirstResponder() -> Bool {
        commandChanged(false)
        return super.resignFirstResponder()
    }
}

extension NSEvent {
    /// Page Up, Page Down, Home or End. The window has no use for them, so a text with the keyboard scrolls.
    var scrollsText: Bool { [kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End].contains(Int(keyCode)) }
}

extension ClipboardModel.Key {
    private static let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8,
                                 kVK_ANSI_9]

    /// The window's own keys. The digits go by their place on the keyboard, as they need Shift on some. So does P where
    /// the keyboard has no Latin letters.
    init?(_ event: NSEvent) {
        let letter = event.charactersIgnoringModifiers?.lowercased()
        switch (Int(event.keyCode), event.modifierFlags.intersection([.command, .option, .control, .shift])) {
        case (kVK_UpArrow, []): self = .up
        case (kVK_DownArrow, []): self = .down
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []): self = .enter
        case (kVK_Space, []): self = .space
        case (kVK_Escape, []): self = .escape
        case (kVK_Tab, []): self = .tab
        case (let code, .option) where letter == "p" || (code == kVK_ANSI_P && letter?.first?.isASCII == false): self = .pin
        case (kVK_Delete, .option): self = .delete
        case (_, .command) where event.characters?.lowercased() == "c": self = .copy
        case (let code, .command):
            guard let index = Self.digits.firstIndex(of: code) else { return nil }
            self = .number(index + 1)
        default: return nil
        }
    }
}
