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
                    ReaderMessage(text: message).background(Glass.firm)
                    Rectangle().fill(Glass.firm).frame(height: PanelMetrics.readerFooterHeight)
                        .overlay(alignment: .top) { GlassLine() }
                } else {
                    ReaderView(model: model, isPage: item.isPDF)
                        .overlay(alignment: .bottom) { if item.isPDF { pageControls } }
                }
            }
            .onChange(of: model.reader.activeHistoryID == item.id, initial: true) { _, isShown in if isShown { hasShownPicture = true } }
        }
    }

    /// They stay when one page can't be shown, so that another can be chosen. After a page that took too long, the others
    /// open only once that page has been drawn, and after a second one not until Inkpluck quits.
    private var pageControls: some View {
        PDFPageControls(pages: model.pages).padding(.bottom, PanelMetrics.readerFooterHeight + 12)
    }

    /// Shown in place of a picture that can't be. While the next picture is being opened, the one before stays.
    private func message(for item: ClipboardItem) -> String? {
        guard !item.isPDF else { return nil }
        if case .reading = model.reader.phase { return hasShownPicture ? nil : "" }
        return model.reader.activeHistoryID == item.id ? nil : model.reader.notice ?? ""
    }
}

/// What the pane shows, with the buttons for all of it.
struct ReaderHeader: View {
    let model: ClipboardModel
    let item: ClipboardItem

    var body: some View {
        HStack(spacing: 6) {
            SymbolButton(symbol: "xmark", name: "Close", symbolSize: 12, action: model.closePane)
            // In a narrow pane the app goes first.
            ViewThatFits(in: .horizontal) {
                if let source = item.source { name(with: source.phrase + (detail.isEmpty ? "" : ", ") + detail) }
                name(with: detail)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            if !item.isPDF || model.pages.state != .missing { buttons }
        }
        .padding(.horizontal, 12)
        .frame(height: PanelMetrics.headerHeight)
        .background(Glass.firm)
    }

    private func name(with detail: String) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Glass.ink).lineLimit(1)
                .truncationMode(.middle(unlessIn: title)).accessibilityAddTraits(.isHeader)
            Text(detail).font(.system(size: 12)).foregroundStyle(Glass.quietInk).fixedSize()
        }
    }

    @ViewBuilder private var buttons: some View {
        Group {
            switch item {
            case .image(let entry): Button("Save Image…") { PictureFile.save(entry, in: model) }
            case .clip: Button("Show in Finder") { model.showInFinder(item.id) }
            }
        }
        .buttonStyle(PanelButtonStyle(kind: .quiet, small: true))
        Button(action: model.copyShown) {
            CopyLabel(title: item.isPDF ? "Copy File" : "Copy Image", isCopied: model.copied == .shown)
        }
        .buttonStyle(PanelButtonStyle(kind: model.reader.picked == .nothing ? .main : .second, small: true))
        .accessibilityIdentifier("copyShown")
    }

    private var title: String {
        if let file = item.clip?.files.first { return file.name }
        // The size of the next picture is known once it is open. Until then the name of the one on view stays.
        guard let picture = model.reader.result else { return " " }
        return Self.isScreenshot(picture.pixels, pixelsPerPoint: picture.pixelsPerPoint) ? "Screenshot" : "Image"
    }

    private var detail: String {
        if let clip = item.clip {
            return clip.files.first?.byteCount?.formatted(.byteCount(style: .file)) ?? ""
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
