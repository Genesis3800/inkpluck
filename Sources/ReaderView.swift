import SwiftUI

extension PanelModel {
    enum Picked { case nothing, words, cells }

    /// What the user selected in the picture, which the reader's main button copies.
    var picked: Picked {
        if isSelectingCells { return previewRowIndices.isEmpty ? .nothing : .cells }
        return hasSelection ? .words : .nothing
    }

    /// The picked words, or all of the picture's text.
    var boxText: String { picked == .words ? selectionText : result?.analysis.transcript ?? "" }
}

/// The picture with the tools below it. It works on its own, without the list.
struct ReaderView: View {
    let reader: PanelModel
    var copied: ClipboardModel.Copied?
    /// The picture is a page of a PDF.
    var isPage = false
    /// The search that found the picture, whose words are marked in it.
    var query = ""
    var hasKeyboard: Binding<Bool>?
    var press: (ClipboardModel.Key) -> Bool = { _ in false }
    var copySelection: (() -> Void)?
    var copyAllText: (() -> Void)?
    /// Text was dragged from the box into another app.
    var draggedOut: () -> Void = {}

    @State private var zoom = CanvasZoom()
    @State private var boxHasKeyboard = false
    /// The arrow keys are at work in the picture.
    @State private var usesKeys = false
    @State private var found: (places: [CGRect], image: ObjectIdentifier)?

    var body: some View {
        VStack(spacing: 0) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Glass.canvas)
            footer
                .frame(height: PanelMetrics.readerFooterHeight)
                .background(Glass.firm)
                .overlay(alignment: .top) { Rectangle().fill(Glass.line).frame(height: 1) }
        }
        .background { shortcuts }
        .task(id: Search(query: query, image: image, usesBackup: reader.result?.usesBackup)) { await findMatches() }
        .onChange(of: message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    /// A page is never in the image history, so the reader's warning that its picture has left it means nothing here.
    private var message: String? { isPage ? reader.notice : reader.footerNotice }

    private var image: ObjectIdentifier? { reader.result.map { ObjectIdentifier($0.image) } }

    // MARK: The picture

    @ViewBuilder private var picture: some View {
        if let result = reader.result {
            if reader.showsTranscript {
                TranscriptView(text: result.analysis.transcript, restoredRanges: reader.nativeRanges, copySelection: copyPicked,
                               keyboard: keyboard) { text, ranges in
                    reader.selectNative(text, ranges: ranges, image: result.image, mode: .transcript)
                }
                .id(ObjectIdentifier(result.image))
                .background(Glass.firm)
            } else {
                canvas(result)
            }
        }
    }

    /// A gesture that began on the picture before this one does nothing to this one.
    private func canvas(_ result: PanelModel.Result) -> some View {
        func isShown() -> Bool { reader.result?.image === result.image }
        let cells = CanvasCellSelection(
            tables: reader.tables, tableID: reader.tableSelection?.tableID, rows: reader.tableSelection?.rows ?? [],
            columns: reader.selectedColumnRange, isActive: reader.isSelectingCells, followsDrag: true,
            commit: { if isShown() { reader.selectCells(tableID: $0, rows: $1, columns: $2, additive: $3) } },
            resize: { if isShown() { reader.resizeCells(tableID: $0, replacingRows: $1, rows: $2, columns: $3) } })
        return SelectionCanvas(
            image: result.image, fragmentMap: result.fragmentMap, fragments: reader.fragments,
            beginTextInteraction: { if isShown() { reader.beginTextInteraction() } },
            commitFragment: { if isShown() { reader.selectWords($0, additive: $1) } },
            removeFragment: reader.removeFragment,
            removeNewestSelection: { isShown() && reader.removeNewestSelection() },
            restoreRemovedSelection: { isShown() && reader.restoreRemovedSelection() },
            copyFragments: copyPicked, unmappedAddition: reader.reportUnmappedAddition, unlocatedText: reader.reportUnlocatedText,
            cellSelection: reader.tables.isEmpty ? nil : cells, links: reader.links,
            copyLink: { isShown() && reader.copyLink($0) }, openLink: { isShown() && reader.openLink($0) },
            matches: found?.image == image ? found?.places ?? [] : [],
            keyboard: keyboard, opening: .framed(tallerThan: isPage ? 1.2 : 2.5), pixelsPerPoint: result.pixelsPerPoint, zoom: zoom)
    }

    private var keyboard: CanvasKeyboard? {
        hasKeyboard.map { hasKeyboard in
            CanvasKeyboard(isHere: hasKeyboard.wrappedValue, changed: { isHere, showsPlace in
                if hasKeyboard.wrappedValue != isHere { hasKeyboard.wrappedValue = isHere }
                // The keyboard can move while this view is being updated.
                Task { usesKeys = showsPlace }
            }, press: press)
        }
    }

    private struct Search: Equatable {
        let query: String
        let image: ObjectIdentifier?
        let usesBackup: Bool?
    }

    private func findMatches() async {
        guard !query.isEmpty, let image, let result = reader.result, let map = result.fragmentMap else { found = nil; return }
        let places = await map.places(of: query, in: result.analysis.transcript)
        if !Task.isCancelled { found = (places, image) }
    }

    // MARK: The tools

    @ViewBuilder private var footer: some View {
        if reader.result == nil, reader.loadProgress == nil {
            Color.clear
        } else if reader.picked == .nothing, !reader.canUndoClearFragments, !isReading, !hasText {
            if reader.result?.readFailed == true {
                VStack(spacing: 8) {
                    Text("Couldn’t read the text in this picture").foregroundStyle(Glass.quietInk)
                    if !isPage, let id = reader.activeHistoryID {
                        Button("Try Again") { reader.selectHistory(id) }.buttonStyle(PanelButtonStyle(small: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReaderMessage(text: message ?? "No text found in this \(isPage ? "page" : "picture")")
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 7) {
                    box
                    row.frame(height: 28)
                }
                buttons.frame(width: 148)
            }
            .padding(12)
        }
    }

    private var hasText: Bool { reader.result?.analysis.transcript.isEmpty == false }
    /// No text has arrived yet, but it still may.
    private var isReading: Bool { reader.result?.awaitingText != false || (!hasText && reader.isPreparingImage) }

    @ViewBuilder private var box: some View {
        if reader.picked == .cells {
            TableCopyPreview(model: reader, focused: $boxHasKeyboard)
        } else if reader.picked == .nothing, isReading {
            HStack(spacing: 8) {
                if let load = reader.loadProgress { ProgressRing(load: load) }
                Text("Reading the text…").foregroundStyle(Glass.quietInk)
            }
            .padding(.leading, 12).padding(.top, 10)
            .modifier(ReaderBox(isEditing: false))
        } else {
            ReaderTextBox(reader: reader, actions: ReaderTextActions(copyAll: reader.picked == .words ? copyPicked : copyAll,
                                                                     stepBack: { _ = press(.escape) }, draggedOut: draggedOut),
                          focused: $boxHasKeyboard)
        }
    }

    /// The hint goes first when the pane is narrow, then the zoom's number. A message then has the row to itself.
    private var row: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { tableSwitch; hint.fixedSize(); Spacer(minLength: 0); tools(withNumber: true) }
            if let notice {
                HStack(spacing: 8) { tableSwitch; noticeText(notice).frame(minWidth: 180); Spacer(minLength: 0); tools(withNumber: true) }
                noticeText(notice).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // The number of cells is also how to choose them without a pointer.
                if reader.picked == .cells {
                    HStack(spacing: 4) { tableSwitch; hint.fixedSize(); Spacer(minLength: 0); tools(withNumber: false) }
                }
                HStack(spacing: 8) { tableSwitch; Spacer(minLength: 0); tools(withNumber: true) }
                HStack(spacing: 8) { tableSwitch; Spacer(minLength: 0); tools(withNumber: false) }
            }
        }
    }

    @ViewBuilder private var tableSwitch: some View {
        if reader.mode == .verify, !reader.tables.isEmpty { WordsTableSwitch(model: reader) }
    }

    private func noticeText(_ notice: String) -> some View {
        Text(verbatim: notice).font(.system(size: 12)).foregroundStyle(Glass.quietInk).lineLimit(2).help(notice)
            .accessibilityIdentifier("copyFooterNotice")
    }

    @ViewBuilder private var hint: some View {
        if let notice {
            noticeText(notice).lineLimit(1)
        } else if reader.picked == .cells {
            TableRangeButton(model: reader)
        } else {
            Text(hintText).font(.system(size: 12)).foregroundStyle(Glass.quietInk)
        }
    }

    private var hintText: LocalizedStringKey {
        // Without places for the letters there is nothing to drag over, and while they may still come there is nothing to say.
        guard reader.mode == .verify, !isReading else { return "" }
        guard reader.result?.fragmentMap != nil, !(reader.fragments.isEmpty && reader.picked == .words) else {
            return reader.isPreparingImage ? "" : "Use Show Transcript to select text"
        }
        if boxHasKeyboard, reader.picked == .words { return "Type to correct it" }
        if usesKeys { return "⇧ and arrows select, ↩ copies" }
        if reader.picked == .words { return "Hold ⌘ and drag to add more" }
        if reader.tables.isEmpty { return isPage ? "Drag over words on the page" : "Drag over words in the picture" }
        return isPage ? "Drag over words or cells on the page" : "Drag over words or cells in the picture"
    }

    /// The main button itself says Copied, so only what else happened is said beside it.
    private var notice: String? { message.flatMap { buttonNotices.contains($0) ? nil : $0 } }
    private var buttonNotices: [String] { reader.picked == .nothing ? ["Copied all text."] : ["Copied selection.", "Copied table."] }

    private func tools(withNumber: Bool) -> some View {
        HStack(spacing: 0) {
            // Live Text's words stand in while the document reader still works.
            if let load = reader.loadProgress, hasText, reader.result?.usesBackup == true { ProgressRing(load: load).padding(.trailing, 6) }
            transcriptButton
            if !reader.showsTranscript {
                SymbolButton(symbol: "minus", name: "Zoom out", size: 26, symbolSize: 12, action: zoom.zoomOut)
                    .disabled(!zoom.canZoomOut).accessibilityIdentifier("zoomOut")
                if withNumber { zoomNumber }
                SymbolButton(symbol: "plus", name: "Zoom in", size: 26, symbolSize: 12, action: zoom.zoomIn)
                    .disabled(!zoom.canZoomIn).accessibilityIdentifier("zoomIn")
            }
        }
        .foregroundStyle(Glass.ink)
    }

    private var transcriptButton: some View {
        SymbolButton(symbol: reader.showsTranscript ? "photo" : "text.alignleft", name: reader.showsTranscript ? "Show Image" : "Show Transcript",
                     size: 26, symbolSize: 12, action: { reader.changeMode(reader.mode == .transcript ? .verify : .transcript) })
            .disabled(!reader.showsTranscript && !hasText)
            .accessibilityIdentifier("toggleTranscript")
    }

    /// Goes back and forth between the size the picture opened at and the size it had on screen.
    private var zoomNumber: some View {
        let name: LocalizedStringKey = zoom.isFitted ? "Actual size" : "Fit in the pane"
        return Button { if zoom.isFitted { zoom.actualSize() } else { zoom.fit() } } label: {
            Text(verbatim: "\(zoom.percent)%").font(.system(size: 12)).monospacedDigit().frame(minWidth: 34, minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityValue(Text(verbatim: "\(zoom.percent)%"))
        .accessibilityIdentifier("actualSize")
    }

    // MARK: Copying

    private func copyPicked() { if let copySelection { copySelection() } else { reader.copy(all: false) } }
    private func copyAll() { if let copyAllText { copyAllText() } else { reader.copy(all: true) } }

    private var saysCopied: Bool {
        copied == (reader.picked == .nothing ? .allText : .selection) || message.map(buttonNotices.contains) == true
    }

    private var buttons: some View {
        VStack(spacing: 2) {
            Group {
                switch reader.picked {
                case .nothing:
                    Button(action: copyAll) { CopyLabel(title: isPage ? "Copy Page Text" : "Copy All Text", isCopied: saysCopied) }
                        .buttonStyle(PanelButtonStyle(fills: true))
                        .disabled(!hasText)
                        .accessibilityIdentifier("copyAllText")
                case .words:
                    Button(action: copyPicked) { CopyLabel(title: "Copy Selection", isCopied: saysCopied) }
                        .buttonStyle(PanelButtonStyle(kind: .main, fills: true))
                        .disabled(reader.selectionText.isEmpty)
                        .accessibilityIdentifier("copySelection")
                case .cells:
                    Button(action: copyPicked) { CopyLabel(title: "Copy Table", isCopied: saysCopied) }
                        .buttonStyle(PanelButtonStyle(kind: .main, fills: true))
                        .accessibilityIdentifier("copyTable")
                }
            }
            .padding(.bottom, 6)
            extras.buttonStyle(PanelButtonStyle(kind: .quiet, small: true, fills: true))
        }
    }

    /// Tools that matter only now and then, each shown only while it has something to do.
    @ViewBuilder private var extras: some View {
        if reader.picked == .cells {
            if reader.tableSelection?.rows.contains(0) == false {
                Toggle("Include headers", isOn: Binding(get: { reader.includesTableHeaders }, set: reader.setIncludesTableHeaders))
                    .toggleStyle(.checkbox).font(.system(size: 12)).foregroundStyle(Glass.ink).frame(height: 26)
                    .accessibilityIdentifier("includeTableHeaders")
            }
        } else if reader.picked == .words {
            if reader.canUndoJoinedLines {
                Button("Undo", action: reader.undoJoinedLines)
                    .help("Restore the original line breaks (⌘Z)").accessibilityIdentifier("undoJoinWrappedLines")
            } else if reader.canJoinWrappedLines {
                Button("Join Wrapped Lines", action: reader.joinWrappedLines)
                    .help("Join wrapped text and preserve separate paragraphs").accessibilityIdentifier("joinWrappedLines")
            }
            Button("Clear", action: reader.clearAllFragments)
                .help("Clear the selections on this picture").accessibilityIdentifier("clearAllFragments")
        } else if reader.canUndoClearFragments, !reader.isSelectingCells {
            Button("Undo", action: reader.undoClearFragments)
                .help("Restore the cleared selections and your edited text (⌘Z)").accessibilityIdentifier("undoClearFragments")
        }
    }

    // MARK: Keys

    /// These work in every state, also while their buttons aren't on view.
    private var shortcuts: some View {
        ZStack {
            Button("Zoom out", action: zoom.zoomOut).keyboardShortcut("-", modifiers: .command)
            Button("Zoom in", action: zoom.zoomIn).keyboardShortcut("=", modifiers: .command)
            EditingKeys(isActive: boxHasKeyboard, copyWithoutSelection: {
                guard reader.picked == .cells else { return false }
                copyPicked()
                return true
            })
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A menu bar app has no Edit menu to send ⌘C, ⌘X, ⌘V and ⌘A to the field being edited, so this does.
private struct EditingKeys: NSViewRepresentable {
    let isActive: Bool
    /// ⌘C with only a caret in a cell copies the whole table.
    let copyWithoutSelection: () -> Bool

    final class KeyView: NSView {
        var isActive = false
        var copyWithoutSelection: () -> Bool = { false }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard isActive, event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
                  let editor = window?.firstResponder as? NSTextView else { return super.performKeyEquivalent(with: event) }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": if editor.selectedRange().length > 0 || !copyWithoutSelection() { editor.copy(nil) }
            case "x" where editor.isEditable: editor.cut(nil)
            case "v" where editor.isEditable: editor.paste(nil)
            case "a": editor.selectAll(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
    }

    func makeNSView(context: Context) -> KeyView { KeyView() }

    func updateNSView(_ view: KeyView, context: Context) {
        view.isActive = isActive
        view.copyWithoutSelection = copyWithoutSelection
    }
}

/// A button's name, or Copied just after it was used. The button keeps its width.
struct CopyLabel: View {
    let title: LocalizedStringKey
    let isCopied: Bool

    var body: some View {
        Text(title).opacity(isCopied ? 0 : 1).accessibilityHidden(isCopied)
            .overlay { if isCopied { Text("Copied") } }
    }
}

/// One line where the tools or the picture would be.
struct ReaderMessage: View {
    let text: String

    var body: some View {
        Text(text).foregroundStyle(Glass.quietInk).multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
