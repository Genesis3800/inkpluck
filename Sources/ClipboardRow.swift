import SwiftUI

/// What a row shows of its item's place in the window: copied, chosen, in the side pane, under the pointer.
struct RowState: Equatable {
    var isCopied = false, isChosen = false, isOpen = false, isHovered = false, isMissing = false
    /// Its files didn't answer in time when they were used. They may still be there.
    var isNotAnswering = false
    /// A dragged pin would go above or below this row.
    var gap: VerticalEdge?
    /// Only for a row of files, which looks at them again at every opening.
    var windowIsOpen = false
}

/// What the rows need to know about the window, read once for all of them. A row that read it itself would be drawn again
/// at every change, and SwiftUI holds on to every row that was scrolled past.
@MainActor
struct RowLook {
    private let copied: ClipboardModel.Copied?, chosen: UUID?, shown: UUID?, hovered: UUID?, gap: PinGap?
    private let missing: Set<UUID>, notAnswering: Set<UUID>, readerHasKeyboard: Bool, isOpen: Bool

    init(_ model: ClipboardModel, _ mouse: ListMouse) {
        (copied, chosen, shown, readerHasKeyboard) = (model.copied, model.chosen, model.shown, model.readerHasKeyboard)
        (missing, notAnswering, isOpen, hovered, gap) = (model.missing, model.notAnswering, model.isOpen, mouse.hovered, mouse.pinGap)
    }

    func state(of item: ClipboardItem) -> RowState {
        let id = item.id
        return RowState(isCopied: copied == .row(id), isChosen: chosen == id && !readerHasKeyboard, isOpen: shown == id || chosen == id,
                        isHovered: hovered == id, isMissing: missing.contains(id), isNotAnswering: notAnswering.contains(id),
                        gap: gap?.row == id ? (gap?.isBelow == true ? .bottom : .top) : nil,
                        windowIsOpen: isOpen && item.clip?.kind == .files)
    }
}

/// One row of the list. A click copies a text, link, colour or file, and opens a picture.
struct ClipboardRow: View {
    let item: ClipboardItem
    let model: ClipboardModel
    let mouse: ListMouse
    /// The search, as TranscriptIndex prepares it. Empty when there is none.
    let query: String
    /// 1 to 9 on the rows that ⌘1 to ⌘9 copy.
    let number: Int?
    /// The list works it out, so that the row is drawn again only when it changes.
    let state: RowState
    /// The files as they are now, once that is known.
    @State private var files: [FileState] = []
    /// The match in a long text, when it is further on than the row's title goes.
    @State private var distantMatch: SearchMatch?

    private var isCopied: Bool { state.isCopied }
    private var isChosen: Bool { state.isChosen }
    /// In the side pane. A chosen row also looks like this while the keyboard is in the picture.
    private var isOpen: Bool { state.isOpen }
    private var isHovered: Bool { state.isHovered }
    /// Solid accent, with white text.
    private var isSolid: Bool { isCopied || isChosen }
    private var isMissing: Bool { state.isMissing || (!files.isEmpty && files.allSatisfy { $0 == .missing }) }

    var body: some View {
        HStack(spacing: 8) {
            if isCopied {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)).frame(width: 18).accessibilityHidden(true)
                Text("Copied")
                Spacer(minLength: 0)
            } else {
                RowLabel(item: item, match: match, isMissing: isMissing, isSolid: isSolid)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
                trailing
            }
        }
        .foregroundStyle(isSolid ? AnyShapeStyle(.white) : AnyShapeStyle(Glass.ink))
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(height: item.isImage ? PanelMetrics.pictureRowHeight : PanelMetrics.rowHeight)
        .background { RowMouse(id: item.id, mouse: mouse, buttonsWidth: CGFloat(buttons.count) * Self.buttonSize + 6) }
        .background(back, in: RoundedRectangle(cornerRadius: PanelMetrics.rowRadius))
        .overlay(alignment: state.gap == .bottom ? .bottom : .top) {
            if state.gap != nil {
                Capsule().fill(.tint).frame(height: 2).padding(.horizontal, 8).allowsHitTesting(false)
            }
        }
        .task(id: state.windowIsOpen) { await checkFiles() }
        .task(id: query) { await findDistantMatch() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.spokenLabel)
        .accessibilityValue(spokenState)
        .accessibilityAddTraits(isChosen || isOpen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.click(item.id) }
        .accessibilityActions {
            Button("Show in Side Pane") { model.show(item.id, hold: true) }
            ForEach(RowAction.groups(for: item, in: model).flatMap(\.self), id: \.name) { Button($0.name, action: $0.run) }
        }
    }

    private var back: AnyShapeStyle {
        if isSolid { return AnyShapeStyle(AccentFill()) }
        if isOpen { return AnyShapeStyle(OpenRowFill()) }
        return isHovered ? AnyShapeStyle(Glass.rowHover) : AnyShapeStyle(.clear)
    }

    // MARK: The right side

    private static let buttonSize: CGFloat = 26

    @ViewBuilder private var trailing: some View {
        // The row's buttons take the place of its marks and of a file's size.
        if let note, !isHovered || isMissing {
            Text(verbatim: note)
                .font(.system(size: 12)).fixedSize().allowsHitTesting(false)
                .foregroundStyle(isSolid ? AnyShapeStyle(.white) : AnyShapeStyle(Glass.quietInk))
        }
        if isHovered {
            HStack(spacing: 0) {
                ForEach(buttons, id: \.name) { button in
                    SymbolButton(symbol: button.symbol, name: LocalizedStringKey(button.name), size: Self.buttonSize,
                                 action: button.run)
                }
            }
        } else {
            RowMarks(isLink: item.clip?.kind == .link, isPinned: item.pin != nil, number: number,
                     ink: isSolid ? AnyShapeStyle(.white) : isOpen ? AnyShapeStyle(Glass.quietInk) : nil)
                .allowsHitTesting(false)
        }
    }

    private var buttons: [(symbol: String, name: String, run: () -> Void)] {
        if isMissing { return [("trash", "Remove", { model.delete(item.id) })] }
        let pin = (item.pin == nil ? "pin" : "pin.fill", item.pin == nil ? "Pin" : "Unpin", { model.togglePin(item.id) })
        return switch item.clip?.kind {
        case .link: [("arrow.up.right", "Open in Browser", { model.openInBrowser(item.id) }), pin]
        case .files: [("folder", "Show in Finder", { model.showInFinder(item.id) }), pin]
        case .text, .color, nil: [pin]
        }
    }

    private var note: String? {
        if isMissing { return "File missing" }
        if state.isNotAnswering { return "Try again" }
        let gone = files.count { $0 == .missing }
        if gone > 0 { return gone == 1 ? "1 file missing" : "\(gone) files missing" }
        guard let files = item.clip?.files, !files.isEmpty else { return nil }
        let sizes = files.compactMap(\.byteCount)
        return sizes.count == files.count ? sizes.reduce(Int64(0)) { $0.addingSize($1) }.formatted(.byteCount(style: .file)) : nil
    }

    // MARK: Files and matches

    private func checkFiles() async {
        // Looking for thousands of files at every opening would keep the disk busy for seconds, and a click on any file would wait
        // for that. So a row of more files than the pane shows doesn't look for them, and never says how many of them are missing.
        // A click, Open or Show in Finder still looks, and says File missing only when none of them is left.
        guard model.isOpen, let clip = item.clip, clip.kind == .files, clip.files.count <= CopiedFiles.mostNames else { return }
        files = await model.clips.fileStates(of: item.id) ?? []
    }

    /// How many characters can come before the words. A file's size takes some of a row.
    private var room: Int { item.clip?.kind == .files ? 14 : 24 }

    private var match: SearchMatch? {
        guard !query.isEmpty else { return nil }
        switch item {
        case .image(let entry): return model.transcript(of: entry.id).flatMap { model.rowMatch(entry.id, query: query, in: $0, room: 14) }
        case .clip(let clip): return model.rowMatch(clip.id, query: query, in: clip.rowTitle, room: room) ?? distantMatch
        }
    }

    private func findDistantMatch() async {
        distantMatch = nil
        guard !query.isEmpty else { return }
        switch item {
        case .image(let entry):
            await model.loadTranscript(of: entry.id)
        case .clip(let clip):
            // The next letter may have been typed already.
            guard !Task.isCancelled, model.rowMatch(clip.id, query: query, in: clip.rowTitle, room: room) == nil,
                  let text = await model.clips.loadText(of: clip.id), !Task.isCancelled else { return }
            let found = await SearchMatch.find(query, in: text, room: room)
            if !Task.isCancelled { distantMatch = found }
        }
    }

    // MARK: VoiceOver

    private var spokenState: String {
        // A picture's row says nothing else about what was found in it.
        let found = item.isImage ? match.map { $0.before + $0.words + $0.after } : nil
        return [isCopied ? "Copied" : nil, found, note, item.pin == nil ? nil : "Pinned", item.source?.phrase]
            .compactMap(\.self).joined(separator: ", ")
    }
}

extension ClipboardItem {
    /// What VoiceOver says for a row.
    var spokenLabel: String {
        switch self {
        case .image(let entry): "Picture, copied \(entry.date.formatted(date: .abbreviated, time: .shortened))"
        case .clip(let clip):
            switch clip.kind {
            case .text: clip.title
            case .link: "Link, \(clip.title)"
            case .color: "Colour, \(clip.title)"
            case .files: clip.files.count == 1 && clip.files[0].isFolder ? "Folder, \(clip.shownTitle)" : "File, \(clip.shownTitle)"
            }
        }
    }
}

/// What a row shows of its item: the app it came from, and a picture or a title. The card under the pointer shows the same during a drag.
struct RowLabel: View {
    let item: ClipboardItem
    var match: SearchMatch?
    var isMissing = false
    var isSolid = false

    var body: some View {
        HStack(spacing: 8) {
            SourceIcon(source: item.source, isSolid: isSolid)
            switch item {
            case .image(let entry):
                RowPicture(image: entry.thumbnail)
                if let match { text(match).lineLimit(2).lineSpacing(1) }
            case .clip(let clip):
                if clip.kind == .color { RowSwatch(text: clip.title) }
                // A name that has to be shown as Finder shows it is shown so during a search too, without the found words in bold.
                let match = clip.shownTitle == clip.rowTitle ? self.match : nil
                Group {
                    if let match { text(match) } else { Text(verbatim: clip.shownTitle) }
                }
                // The end of a file's name tells versions and types apart.
                .lineLimit(1).truncationMode(clip.kind == .files && match == nil ? .middle(unlessIn: clip.shownTitle) : .tail)
                .foregroundStyle(isSolid ? AnyShapeStyle(.white) : AnyShapeStyle(isMissing ? Glass.quietInk : Glass.ink))
            }
        }
        .font(.system(size: 13))
    }

    private func text(_ match: SearchMatch) -> Text {
        let words = Text(verbatim: match.words).bold()
        let marked = isSolid ? words.underline() : words.foregroundStyle(Glass.match)
        return Text("\(Text(verbatim: match.before))\(marked)\(Text(verbatim: match.after))")
    }
}

/// The app that something was copied in, or a cloud for another device.
private struct SourceIcon: View {
    let source: CopySource?
    let isSolid: Bool

    var body: some View {
        // Without a source the place stays empty, so that the texts line up.
        ZStack {
            Color.clear
            if source == .otherDevice {
                symbol("icloud")
            } else if let app = source.map({ AppIdentity.of($0.rawValue) }) {
                if app.isInstalled { app.icon.resizable().interpolation(.high).scaledToFit() } else { symbol("app.dashed") }
            }
        }
        .frame(width: 20, height: 20).accessibilityHidden(true)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 13))
            .foregroundStyle(isSolid ? AnyShapeStyle(.white) : AnyShapeStyle(Glass.quietInk))
    }
}

/// At the right of a row: a symbol for a link, then the number that copies the row with Command, or a pin. Each has a column
/// of its own, and they differ in colour as well as in shape, because ⌘ and the link symbol look alike when small.
private struct RowMarks: View {
    let isLink: Bool
    let isPinned: Bool
    let number: Int?
    /// For all of them on a coloured row.
    let ink: AnyShapeStyle?

    var body: some View {
        HStack(spacing: 8) {
            if isLink {
                Image(systemName: "link").font(.system(size: 11, weight: .medium)).foregroundStyle(ink ?? AnyShapeStyle(Glass.link))
            }
            Group {
                // Only a search result can have both.
                if isPinned, number != nil { pin }
                // A link's symbol stays in its column on rows without a number.
                if isLink || isPinned || number != nil {
                    Group {
                        if let number { Text(verbatim: "⌘\(number)").monospacedDigit() } else { pin.opacity(isPinned ? 1 : 0) }
                    }
                    .frame(width: 26)
                }
            }
            .font(.system(size: 11)).foregroundStyle(ink ?? AnyShapeStyle(Glass.faintInk))
        }
    }

    private var pin: some View { Image(systemName: "pin.fill") }
}

private struct RowSwatch: View {
    let text: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        let color = ClipKind.color(text).map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue, opacity: $0.opacity) }
        shape.fill(color ?? .clear)
            .overlay { shape.strokeBorder(Glass.fieldLine, lineWidth: 0.5) }
            .frame(width: 16, height: 16)
            .frame(width: 18)
    }
}

/// A picture in its own proportions, at most 140 by 56 points.
private struct RowPicture: View {
    let image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size(of: image).width, height: size(of: image).height, alignment: .topLeading)
            } else {
                Image(systemName: "photo").foregroundStyle(Glass.quietInk).frame(width: 75, height: 56).background(Glass.button)
            }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(Glass.line, lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private func size(of image: CGImage) -> CGSize {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        // A long page shows its top instead of all of it as a sliver.
        let scale = height > 2 * width ? 46 / width : min(140 / width, 56 / height)
        return CGSize(width: max(width * scale, 28), height: min(max(height * scale, 28), 56))
    }
}

/// Where a search's words are in a text, with as much of the text around them as a row shows.
struct SearchMatch: Equatable, Sendable {
    let before: String
    let words: String
    let after: String

    /// Finds what TranscriptIndex finds: capitals, line breaks and the way an accent is written make no difference.
    /// `room` is how many characters of the row can come before the words. A text that starts further back loses its start.
    init?(_ query: String, in text: String, room: Int) {
        // With as many marks on a letter as the search keeps. Foundation takes very long for more of them.
        let line = TranscriptIndex.withFewerMarks(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Foundation takes twenty times as long in a long text. It also passes over a match that ends before a vowel sign or a
        // tone mark, as while typing a word in Hindi or Thai.
        guard let range = TranscriptIndex.ranges(of: query, in: line, limit: 1).first.flatMap({ Range($0, in: line) })
                ?? line.range(of: query, options: .caseInsensitive) else { return nil }
        var start = line.startIndex
        if let nearby = line.index(range.lowerBound, offsetBy: -room, limitedBy: line.startIndex), nearby > line.startIndex {
            let lead = line[line.index(nearby, offsetBy: room / 2)..<range.lowerBound]
            start = lead.firstIndex(of: " ").map(line.index(after:)) ?? lead.startIndex
            // A space and an accent after it are one character. A match that starts with the accent starts inside it.
            start = min(start, range.lowerBound)
        }
        before = (start > line.startIndex ? "…" : "") + line[start..<range.lowerBound]
        words = String(line[range])
        after = String(line[range.upperBound...].prefix(200))
    }

    /// The same for a text that may be long.
    @concurrent
    static func find(_ query: String, in text: String, room: Int) async -> SearchMatch? {
        Task.isCancelled ? nil : SearchMatch(query, in: text, room: room)
    }
}

/// Something a row's menu offers. VoiceOver offers the same.
struct RowAction {
    let name: String
    /// Only shown in the menu. The search field and the window see the keys themselves.
    var key = ""
    var modifiers: NSEvent.ModifierFlags = []
    let run: () -> Void

    @MainActor
    static func groups(for item: ClipboardItem, in model: ClipboardModel) -> [[RowAction]] {
        let id = item.id
        func copy(_ name: String) -> RowAction { RowAction(name: name, key: "\r") { model.copyAndClose(id) } }
        let own: [RowAction] = switch item {
        case .image(let entry):
            [copy("Copy Image"),
             RowAction(name: "Copy All Text") {
                 Task {
                     // A picture without text, or one that hasn't been read yet, says so in the side pane.
                     if let text = await model.reader.savedText(of: id), !text.isEmpty { model.copyText(text, from: id) }
                     else { model.show(id, hold: true) }
                 }
             },
             RowAction(name: "Save Image…", key: "s", modifiers: .command) { PictureFile.save(entry, in: model) }]
        case .clip(let clip):
            switch clip.kind {
            case .link:
                [copy("Copy Link"), RowAction(name: "Open in Browser") { model.openInBrowser(id) }]
            case .files:
                [copy("Copy File"), RowAction(name: "Open") { model.openFile(id) },
                 RowAction(name: "Show in Finder") { model.showInFinder(id) },
                 RowAction(name: "Copy Path") { model.copyText(clip.files.map(\.path).joined(separator: "\n"), from: id) }]
            case .text, .color:
                [copy("Copy"), RowAction(name: "Copy as Plain Text") { model.copyAndClose(id, plain: true) },
                 RowAction(name: "Edit…") { model.edit(id) }]
            }
        }
        return [own, [RowAction(name: item.pin == nil ? "Pin" : "Unpin", key: "p", modifiers: .option) { model.togglePin(id) },
                      RowAction(name: "Delete", key: "\u{8}", modifiers: .option) { model.delete(id) }]]
    }
}

extension Text.TruncationMode {
    /// In the middle, except in a text with characters that can make macOS 26 and 27.0 shorten it in the middle for ever, which
    /// would stop Inkpluck at every launch (reported to Maccy as #1382, #1520 and #1658).
    static func middle(unlessIn text: String) -> Self {
        text.unicodeScalars.contains { $0 == "\u{FFFC}" || $0 == "\u{200C}" } ? .tail : .middle
    }
}
