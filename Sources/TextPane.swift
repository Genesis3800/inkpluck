import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The side pane for a text, a link, a colour or files.
struct TextPane: View {
    let model: ClipboardModel
    let clip: Clip
    /// Read once for each clip, as it can be many megabytes.
    @State private var text: String?
    @State private var editor = ClipTextEditor()

    private var isEditing: Bool { model.editing == clip.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if clip.kind == .files { CopiedFiles(model: model, clip: clip) } else { words }
            Spacer(minLength: 0)
            let copied = clip.copiedLine(from: clip.source?.phrase)
            Text(copied)
                // A long name of an app gives way, not the time.
                .font(.system(size: 12)).foregroundStyle(Glass.quietInk).lineLimit(1).truncationMode(.middle(unlessIn: copied))
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity, minHeight: PanelMetrics.barHeight, maxHeight: PanelMetrics.barHeight, alignment: .leading)
                .overlay(alignment: .top) { GlassLine() }
        }
        .background(Glass.firm)
        .foregroundStyle(Glass.ink)
        .onChange(of: clip) { text = wholeText }
        .onChange(of: isEditing, initial: true) {
            text = wholeText
            if isEditing { model.editedText = { [editor] in editor.view?.text } }
        }
    }

    /// Files have none, and reading the clip of thousands of them would hold up the window.
    private var wholeText: String? { clip.kind == .files ? nil : model.clips.text(of: clip.id) }

    private var header: some View {
        HStack(spacing: 6) {
            if isEditing {
                Spacer()
                Button("Cancel") { model.cancelEditing() }.buttonStyle(PanelButtonStyle(kind: .quiet, small: true))
                Button("Save") { model.finishEditing() }.buttonStyle(PanelButtonStyle(kind: .main, small: true))
                    .keyboardShortcut(.return, modifiers: .command)
            } else {
                SymbolButton(symbol: "xmark", name: "Close", symbolSize: 12) { model.closePane() }
                Spacer()
                if clip.kind == .text { SymbolButton(symbol: "pencil", name: "Edit") { model.edit(clip.id) } }
                SymbolButton(symbol: clip.pin == nil ? "pin" : "pin.fill", name: clip.pin == nil ? "Pin" : "Unpin") { model.togglePin(clip.id) }
                SymbolButton(symbol: "trash", name: "Delete") { model.delete(clip.id) }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: PanelMetrics.headerHeight)
    }

    @ViewBuilder private var words: some View {
        let shown = text ?? clip.title
        if clip.kind == .color, let color = ClipKind.color(shown) {
            ColorSwatch(color: Color(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.opacity))
                .padding(EdgeInsets(top: 6, leading: 22, bottom: 8, trailing: 24))
        }
        ClipText(text: shown, isAddress: clip.kind == .link, query: isEditing ? "" : model.query, isEditing: isEditing,
                 pasteboard: model.pasteboard, editor: editor, drag: TextDrag(model), escape: model.escape)
        if clip.kind == .link, !isEditing {
            Button { model.openInBrowser(clip.id) } label: { Label("Open in Browser", systemImage: "arrow.up.right") }
                .buttonStyle(PanelButtonStyle())
                .padding(EdgeInsets(top: 10, leading: 22, bottom: 14, trailing: 24))
        }
    }
}

extension Clip {
    /// Where and when it was copied, such as "Pinned. Copied from Safari on Sunday at 12:38".
    func copiedLine(from source: String? = nil, now: Date = .now, calendar: Calendar = .current) -> String {
        let style = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let monthAndDay = style.day().month(.wide)
        let day = switch days {
        case 0: "today"
        case 1: "yesterday"
        case 2...6: "on " + date.formatted(style.weekday(.wide))
        default: "on " + date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? monthAndDay : monthAndDay.year())
        }
        return (pin == nil ? "" : "Pinned. ") + "Copied \(source.map { $0 + " " } ?? "")\(day) at " + date.formatted(style.hour().minute())
    }
}

/// A copied colour, over a checkerboard where it is see-through.
struct ColorSwatch: View {
    let color: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var squares = Path()
            for row in 0..<Int(size.height / 8) + 1 {
                for column in stride(from: row % 2, to: Int(size.width / 8) + 1, by: 2) {
                    squares.addRect(CGRect(x: column * 8, y: row * 8, width: 8, height: 8))
                }
            }
            context.fill(squares, with: .color(Color(white: 0.8)))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color))
        }
        .frame(height: 128)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Glass.line) }
        // The text below names the colour.
        .accessibilityHidden(true)
    }
}

// MARK: Files

struct CopiedFiles: View {
    let model: ClipboardModel
    let clip: Clip
    /// Empty until the files have been looked for.
    @State private var states: [FileState] = []
    /// Up to this many names are laid out as before, so VoiceOver reads them one by one where they fit. Thousands would take
    /// seconds to lay out, and nobody reads that many here, so the pane shows this many of them in rows of one height that
    /// needn't be measured. Show in Finder and Copy Path have them all.
    static let mostNames = 100

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if clip.files.count == 1 {
                single(clip.files[0])
            } else if clip.files.count <= Self.mostNames {
                let list = VStack(alignment: .leading, spacing: 0) {
                    ForEach(clip.files.indices, id: \.self) { row($0) }
                }
                ViewThatFits(in: .vertical) {
                    list
                    ScrollView { list }
                }
            } else {
                let shown = clip.files.indices.prefix(Self.mostNames)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(shown, id: \.self) { row($0) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                // As high as the names, or as the room there is. Every name takes a row, so they needn't be measured.
                .frame(maxHeight: CGFloat(shown.count) * PanelMetrics.rowHeight)
                if clip.files.count > shown.count {
                    Text(verbatim: "and \((clip.files.count - shown.count).formatted()) more")
                        .font(.system(size: 13)).foregroundStyle(Glass.quietInk)
                        .padding(.leading, 26)
                        .frame(height: PanelMetrics.rowHeight)
                }
            }
            if !isMissing {
                HStack(spacing: 8) {
                    Button("Show in Finder") { model.showInFinder(clip.id) }
                    Button("Open") { model.openFile(clip.id) }
                    Button("Copy Path") { model.copyText(clip.files.map(\.path).joined(separator: "\n"), from: clip.id) }
                }
                .buttonStyle(PanelButtonStyle())
                .padding(.top, 16)
            }
        }
        .padding(EdgeInsets(top: 2, leading: 22, bottom: 14, trailing: 24))
        .task(id: clip.id) {
            states = []
            // Only the files whose names it shows. A look at thousands of them would hold up a click on any other file.
            states = await model.clips.fileStates(of: clip.id, first: Self.mostNames) ?? []
        }
    }

    private func single(_ file: CopiedFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: file.isFolder ? "folder" : "doc")
                .font(.system(size: 60, weight: .light)).foregroundStyle(isMissing ? Glass.quietInk : Glass.accentInk)
                .padding(.vertical, 14)
                .accessibilityHidden(true)
            Text(file.shownName).font(.system(size: 15, weight: .semibold))
            Text(isMissing ? "File missing" : isNotAnswering ? "This took too long. Try again."
                : Self.details(size: file.byteCount, path: file.path))
                .font(.system(size: 13)).foregroundStyle(Glass.quietInk).lineLimit(3).padding(.top, 3)
        }
    }

    private func row(_ index: Int) -> some View {
        let file = clip.files[index]
        return HStack(spacing: 8) {
            Image(systemName: file.isFolder ? "folder" : "doc").frame(width: 18).foregroundStyle(Glass.quietInk).accessibilityHidden(true)
            Text(file.shownName).font(.system(size: 13)).lineLimit(1).truncationMode(.middle(unlessIn: file.shownName))
            Spacer(minLength: 8)
            Text(isMissing(index) ? "File missing" : isNotAnswering ? "Try again" : file.byteCount.map(Self.size) ?? "")
                .font(.system(size: 12)).foregroundStyle(Glass.quietInk)
        }
        .frame(height: PanelMetrics.rowHeight)
        .accessibilityElement(children: .combine)
    }

    private func isMissing(_ index: Int) -> Bool { model.missing.contains(clip.id) || (states.indices.contains(index) && states[index] == .missing) }
    private var isMissing: Bool { clip.files.indices.allSatisfy(isMissing) }
    /// The files didn't answer in time when they were used. They may still be there, so the buttons stay.
    private var isNotAnswering: Bool { model.notAnswering.contains(clip.id) }

    private static func size(_ byteCount: Int64) -> String { byteCount.formatted(.byteCount(style: .file)) }

    /// Such as "312 MB, in Documents › Open weekend".
    static func details(size: Int64?, path: String) -> String {
        var folders = path.split(separator: "/").dropLast().map(String.init)
        // The user's own folder goes without saying.
        if folders.count > 2, folders[0] == "Users" { folders.removeFirst(2) }
        if folders.starts(with: ["Library", "Mobile Documents", "com~apple~CloudDocs"]) { folders.replaceSubrange(0..<3, with: ["iCloud Drive"]) }
        if folders.count > 1, folders[0] == "Volumes" { folders.removeFirst() }
        let place = folders.joined(separator: " › ")
        guard let size else { return place.isEmpty ? "" : "In " + place }
        return Self.size(size) + (place.isEmpty ? "" : ", in " + place)
    }
}

// MARK: Text

/// Reaches the text view when an edit is saved. Following each keystroke instead would copy the whole text each time.
@MainActor
final class ClipTextEditor {
    weak var view: ClipTextView?
}

/// A copied text to read, select and edit. It is as high as its text, up to the height there is, and then scrolls.
struct ClipText: NSViewRepresentable {
    let text: String
    /// A web address has no spaces to wrap at, so it wraps anywhere.
    var isAddress = false
    /// Marks these words and scrolls to the first.
    var query = ""
    var isEditing = false
    let pasteboard: NSPasteboard
    let editor: ClipTextEditor
    var drag = TextDrag()
    let escape: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let view = ClipTextView(usingTextLayoutManager: true)
        view.autoresizingMask = .width
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.drawsBackground = false
        view.isRichText = false
        view.isEditable = false
        view.allowsUndo = true
        // A copied text stays exactly as it was typed.
        view.enabledTextCheckingTypes = 0
        view.smartInsertDeleteEnabled = false
        view.inlinePredictionType = .no
        // Writing Tools can send text off the Mac. Everything here stays on it.
        view.writingToolsBehavior = .none
        view.textContainerInset = NSSize(width: ClipTextView.margins.left, height: 6)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityIdentifier("clipText")
        view.setAccessibilityLabel("Copied text")
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ClipTextView else { return }
        editor.view = view
        view.pasteboard = pasteboard
        view.drag = drag
        view.escape = escape
        func resolved(_ color: Glass) -> Color.Resolved { color.resolve(in: context.environment).resolve(in: context.environment) }
        view.show(text, look: .init(isAddress: isAddress, isCode: !isAddress && ClipTextView.looksLikeCode(text),
                                    ink: resolved(Glass.ink), match: resolved(Glass.match)), query: query)
        view.setEditing(isEditing)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let view = scroll.documentView as? ClipTextView else { return nil }
        let size = proposal.replacingUnspecifiedDimensions(by: CGSize(width: PanelMetrics.textPaneWidth, height: PanelMetrics.height))
        return CGSize(width: size.width, height: isEditing ? size.height : min(size.height, view.height(forWidth: size.width)))
    }
}

/// TextKit 2 lays out only the paragraphs on view, so a text of many megabytes opens at once.
final class ClipTextView: NSTextView {
    struct Look: Equatable {
        var isAddress: Bool
        var isCode: Bool
        var ink: Color.Resolved
        var match: Color.Resolved
    }

    static let margins: (left: CGFloat, right: CGFloat) = (22, 24)
    /// Longer lines are tiring to read in the wide pane.
    static let widestText: CGFloat = 580
    /// Marking every match of one letter in a very large text would take long, and nobody looks at that many.
    private nonisolated static let mostMatches = 1000

    var pasteboard = NSPasteboard.general
    var drag = TextDrag()
    var escape: () -> Void = {}
    private var shown: String?
    private var hasEdits = false
    private var look: Look?
    private var query = ""
    private var marking: Task<Void, Never>?
    private var measured: (width: CGFloat, height: CGFloat)?
    /// Its own, as the window's would still undo an edit after it was saved.
    private let edits = UndoManager()
    override var undoManager: UndoManager? { edits }

    // MARK: Showing

    func show(_ text: String, look: Look, query: String) {
        guard text != shown || look != self.look || query != self.query else { return }
        self.look = look
        self.query = query
        measured = nil
        if text != shown {
            shown = text
            display(text)
        }
        style()
    }

    func setEditing(_ editing: Bool) {
        guard editing != isEditable else { return }
        isEditable = editing
        edits.removeAllActions()
        if editing {
            window?.makeFirstResponder(self)
        } else {
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            // Cancel leaves the text as it was. After Save it is already there.
            if hasEdits, let shown {
                display(shown)
                style()
            }
        }
    }

    /// A pane that opens for editing gets the keyboard once it is in the window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isEditable { window?.makeFirstResponder(self) }
    }

    private func display(_ text: String) {
        let pieces = Self.pieces(of: text)
        isInPieces = pieces != nil
        string = pieces ?? text
        hasEdits = false
        scroll(.zero)
    }

    override func didChangeText() {
        super.didChangeText()
        hasEdits = true
    }

    private func style() {
        marking?.cancel()
        guard let look, let textStorage else { return }
        let font = look.isCode ? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 15)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (look.isCode ? 21 : 23) - (font.ascender - font.descender + font.leading).rounded(.up)
        paragraph.lineBreakMode = look.isAddress ? .byCharWrapping : .byWordWrapping
        let ink = NSColor(Color(look.ink)), match = NSColor(Color(look.match))
        typingAttributes = [.font: font, .paragraphStyle: paragraph, .foregroundColor: ink]
        insertionPointColor = ink
        textStorage.setAttributes(typingAttributes, range: NSRange(location: 0, length: textStorage.length))
        guard !query.isEmpty else { return }
        marking = Task(name: "Find matches") { [weak self, string, query] in
            let ranges = await Self.matches(of: query, in: string)
            guard !Task.isCancelled, let first = ranges.first else { return }
            textStorage.beginEditing()
            for range in ranges {
                textStorage.addAttributes([.foregroundColor: match, .backgroundColor: match.withAlphaComponent(0.16)], range: range)
            }
            textStorage.endEditing()
            self?.scrollRangeToVisible(first)
        }
    }

    @concurrent static func matches(of query: String, in text: String) async -> [NSRange] {
        TranscriptIndex.ranges(of: query, in: text, limit: mostMatches)
    }

    /// Several lines, at least half of them indented or with typical code characters.
    static func looksLikeCode(_ text: String) -> Bool {
        let lines = text.prefix(5000).split(whereSeparator: \.isNewline)
        let code = lines.count { $0.hasPrefix("\t") || $0.hasPrefix("  ") || $0.contains(" = ") || "{}[];\\".contains($0.last ?? " ") }
        return lines.count > 1 && code * 2 >= lines.count
    }

    // MARK: Size

    /// The height of the whole text, or of enough of it to fill any pane.
    func height(forWidth width: CGFloat) -> CGFloat {
        if let measured, measured.width == width { return measured.height }
        fit(width)
        var bottom: CGFloat = 0
        textLayoutManager?.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout, .ensuresExtraLineFragment]) {
            bottom = $0.layoutFragmentFrame.maxY
            return bottom < 3000
        }
        let height = (bottom + 2 * textContainerInset.height).rounded(.up)
        measured = (width, height)
        return height
    }

    override func setFrameSize(_ newSize: NSSize) {
        let hasNewWidth = newSize.width != frame.width
        super.setFrameSize(newSize)
        // The scroll view's width, so a scroll bar that takes up room doesn't wrap the text anew.
        if hasNewWidth { fit(enclosingScrollView?.frame.width ?? newSize.width) }
    }

    private func fit(_ width: CGFloat) {
        let width = max(1, min(width - Self.margins.left - Self.margins.right, Self.widestText))
        if let textContainer, textContainer.size.width != width {
            textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    // MARK: Very long lines

    /// Text is laid out a paragraph at a time, which takes seconds for one of several megabytes, such as minified code. It is
    /// shown in pieces instead. The breaks between them never leave this view.
    private static let pieceBreak = "\u{2029}"
    private static let longestPiece = 10_000
    private var isInPieces = false

    /// The text without the breaks between pieces.
    var text: String { whole(string) }
    private func whole(_ text: String) -> String { isInPieces ? text.replacingOccurrences(of: Self.pieceBreak, with: "") : text }

    /// Nil when no line is long enough to need pieces.
    private static func pieces(of text: String) -> String? {
        guard text.utf8.count > longestPiece else { return nil }
        let source = NSMutableString(string: text)
        var cuts: [Int] = [], start = 0
        while start < source.length {
            var end = 0, contentsEnd = 0
            source.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            while end - start > 2 * longestPiece {
                let character = source.rangeOfComposedCharacterSequence(at: start + longestPiece)
                // One character can be longer than a piece, such as a letter with thousands of accents. The cut then goes after
                // it, and none goes at the end of the line, which would show an empty line.
                start = character.location > start ? character.location : NSMaxRange(character)
                guard start < contentsEnd else { break }
                cuts.append(start)
            }
            start = end
        }
        // A text with such breaks of its own couldn't be put together again.
        guard !cuts.isEmpty, source.range(of: pieceBreak, options: .literal).location == NSNotFound else { return nil }
        let pieces = NSMutableString()
        for (start, end) in zip([0] + cuts, cuts + [source.length]) {
            if start > 0 { pieces.append(pieceBreak) }
            pieces.append(source.substring(with: NSRange(location: start, length: end - start)))
        }
        return pieces as String
    }

    // MARK: Keyboard and clipboard

    /// Copying, dragging and services all write the selection here.
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let text = string as NSString
        let selected = selectedRanges.map { text.substring(with: $0.rangeValue) }.joined()
        return pboard.setString(whole(selected), forType: type)
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    /// Copies the selected part. The window stays open.
    override func copy(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        _ = writeSelection(to: pasteboard, types: [.string])
    }

    override func cut(_ sender: Any?) {
        copy(sender)
        delete(sender)
    }

    override func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        super.draggingSession(session, willBeginAt: screenPoint)
        drag.started()
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        super.draggingSession(session, endedAt: screenPoint, operation: operation)
        drag.ended(with: operation, at: screenPoint, from: window)
    }

    override func cancelOperation(_ sender: Any?) { escape() }

    /// Typing goes to the search, also after a click in the text.
    override func keyDown(with event: NSEvent) {
        if isEditable || event.scrollsText || Int(event.keyCode) == kVK_Tab { super.keyDown(with: event) } else { nextResponder?.keyDown(with: event) }
    }

    /// The usual shortcuts, as in the search field.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let key = event.characters?.lowercased()
        let hasKeyboard = window?.firstResponder === self
        // A selection here is what the user means, also while the search field has the keyboard, unless part of that is selected.
        let isSelectedElsewhere = !hasKeyboard && (window?.firstResponder as? NSTextView)?.selectedRange().length ?? 0 > 0
        switch (flags, key) {
        case (.command, "c") where selectedRange().length > 0 && !isSelectedElsewhere: copy(nil)
        case (.command, "a") where hasKeyboard: selectAll(nil)
        case (.command, "x") where hasKeyboard && isEditable: cut(nil)
        case (.command, "v") where hasKeyboard && isEditable: pasteAsPlainText(nil)
        case (.command, "z") where hasKeyboard && isEditable: edits.undo()
        case ([.command, .shift], "z") where hasKeyboard && isEditable: edits.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}
