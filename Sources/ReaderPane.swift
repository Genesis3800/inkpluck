import SwiftUI

/// The side pane for a picture or a PDF page: its header with Close, Save Image and Copy Image, and the reader.
struct ReaderPane: View {
    let model: ClipboardModel
    /// The reader holds the picture it last showed. A pane that has just opened stays empty rather than flash that one.
    @State private var hasShownPicture = false

    var body: some View {
        if let item = model.item(model.shown) {
            VStack(spacing: 0) {
                ReaderHeader(model: model, item: item)
                if item.isPDF, model.pages.state != .ready {
                    PDFStateView(pages: model.pages).overlay(alignment: .bottom) { pageControls }
                } else if let message = message(for: item) {
                    ReaderMessage(text: message).background(Glass.canvas)
                    Rectangle().fill(Glass.firm).frame(height: PanelMetrics.readerFooterHeight)
                        .overlay(alignment: .top) { Rectangle().fill(Glass.line).frame(height: 1) }
                } else {
                    ReaderView(reader: model.reader, copied: model.copied, isPage: item.isPDF, query: model.isSearching ? model.query : "",
                               hasKeyboard: Binding(get: { model.readerHasKeyboard }, set: { model.readerHasKeyboard = $0 }),
                               press: model.press, copySelection: model.copySelection, copyAllText: model.copyAllText,
                               drag: TextDrag(model))
                        .overlay(alignment: .bottom) { if item.isPDF { pageControls } }
                }
            }
            .onChange(of: model.reader.activeHistoryID == item.id, initial: true) { _, isShown in if isShown { hasShownPicture = true } }
        }
    }

    /// They stay when one page can't be shown, as the others still can.
    private var pageControls: some View {
        PDFPageControls(pages: model.pages).padding(.bottom, PanelMetrics.readerFooterHeight + 12)
    }

    /// Shown in place of a picture that can't be. While the next picture is being opened, the one before stays.
    private func message(for item: ClipboardItem) -> String? {
        guard !item.isPDF else { return nil }
        if case .reading = model.reader.phase { return hasShownPicture ? nil : "" }
        return model.reader.activeHistoryID == item.id ? nil : model.reader.footerNotice ?? ""
    }
}

/// What the pane shows, with the buttons for all of it.
struct ReaderHeader: View {
    let model: ClipboardModel
    let item: ClipboardItem

    var body: some View {
        HStack(spacing: 6) {
            SymbolButton(symbol: "xmark", name: "Close", symbolSize: 12, action: model.closePane)
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Glass.ink).lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Text(detail).font(.system(size: 12)).foregroundStyle(Glass.quietInk).fixedSize()
            Spacer(minLength: 0)
            Group {
                switch item {
                case .image(let entry): Button("Save Image…") { PictureFile.save(entry, in: model) }
                case .clip: Button("Show in Finder") { model.showInFinder(item.id) }
                }
            }
            .buttonStyle(PanelButtonStyle(kind: .quiet, small: true))
            Button(action: model.copyShown) {
                CopyLabel(title: item.isPDF ? "Copy File" : "Copy Image", isCopied: isCopied)
            }
            .buttonStyle(PanelButtonStyle(kind: model.reader.picked == .nothing ? .main : .second, small: true))
            .accessibilityIdentifier("copyShown")
        }
        .padding(.horizontal, 12)
        .frame(height: PanelMetrics.headerHeight)
        .background(Glass.firm)
    }

    private var isCopied: Bool { model.copied == .picture || model.copied == .file }

    private var title: String {
        if let file = item.clip?.files.first { return file.name }
        // The size of the next picture is known once it is open. Until then the name of the one on view stays.
        guard let picture = model.reader.result else { return " " }
        return Self.isScreenshot(picture.pixels, pixelsPerPoint: picture.pixelsPerPoint) ? "Screenshot" : "Image"
    }

    private var detail: String {
        if let clip = item.clip {
            let size = clip.files.first?.byteCount ?? clip.byteCount
            return size > 0 ? size.formatted(.byteCount(style: .file)) : ""
        }
        return Self.time(of: item.date)
    }

    /// A Retina capture has two pixels per point, and one of a whole ordinary screen has that screen's size.
    static func isScreenshot(_ pixels: CGImage, pixelsPerPoint: CGFloat) -> Bool {
        pixelsPerPoint > 1 || NSScreen.screens.contains {
            $0.frame.width * $0.backingScaleFactor == CGFloat(pixels.width) && $0.frame.height * $0.backingScaleFactor == CGFloat(pixels.height)
        }
    }

    static func time(of date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}
