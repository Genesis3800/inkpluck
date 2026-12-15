import SwiftUI
import UniformTypeIdentifiers

/// The side pane for a picture or a PDF page: its header with Close, Save Image and Copy Image, and the reader.
struct ReaderPane: View {
    let model: ClipboardModel
    /// The reader holds the picture it last showed. A pane that has just opened stays empty rather than flash that one.
    @State private var hasShownPicture = false

    var body: some View {
        if let item = model.item(model.shown) {
            VStack(spacing: 0) {
                ReaderHeader(model: model, item: item)
                if let message = message(for: item) {
                    ReaderMessage(text: message).background(Glass.canvas)
                    Rectangle().fill(Glass.firm).frame(height: PanelMetrics.readerFooterHeight)
                        .overlay(alignment: .top) { Rectangle().fill(Glass.line).frame(height: 1) }
                } else {
                    ReaderView(reader: model.reader, copied: model.copied, isPage: item.isPDF, query: model.isSearching ? model.query : "",
                               hasKeyboard: Binding(get: { model.readerHasKeyboard }, set: { model.readerHasKeyboard = $0 }),
                               press: model.press, copySelection: model.copySelection, copyAllText: model.copyAllText,
                               draggedOut: { model.dragEnded(dropped: true) })
                        .overlay(alignment: .bottom) {
                            if item.isPDF, model.pages.pageCount > 1 {
                                PageControl(pages: model.pages).padding(.bottom, PanelMetrics.readerFooterHeight + 12)
                            }
                        }
                }
            }
            .onChange(of: model.reader.activeHistoryID == item.id, initial: true) { _, isShown in if isShown { hasShownPicture = true } }
        }
    }

    /// Shown in place of a picture that can't be. While the next picture is being opened, the one before stays.
    private func message(for item: ClipboardItem) -> String? {
        if item.isPDF {
            return switch model.pages.state {
            case .ready: nil
            case .closed, .opening: ""
            case .downloading: "Downloading from iCloud…"
            case .missing: "File missing"
            case .locked: "This PDF needs a password"
            case .unreadable: "This PDF can’t be opened"
            }
        }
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
                if item.isPDF {
                    Button("Show in Finder") { model.showInFinder(item.id) }
                } else {
                    Button("Save Image…", action: save)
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
        .onChange(of: isCopied) { if isCopied { AccessibilityNotification.Announcement("Copied").post() } }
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

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        // As macOS names its own screenshots.
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        panel.nameFieldStringValue = "\(title) \(time.string(from: item.date)).png"
        // The clipboard window floats above everything, so it would cover the save panel.
        model.closeWindow()
        NSApp.activate()
        Task { [reader = model.reader, id = item.id] in
            guard await panel.begin() == .OK, let url = panel.url else { return }
            do { try await reader.savePicture(id, to: url) } catch { NSAlert(error: error).runModal() }
        }
    }
}

/// Goes through a PDF's pages.
private struct PageControl: View {
    let pages: PDFPages

    var body: some View {
        HStack(spacing: 2) {
            SymbolButton(symbol: "chevron.left", name: "Previous page", symbolSize: 13) { pages.go(to: pages.page - 1) }
                .disabled(pages.page == 0)
            Text("\(pages.page + 1) of \(pages.pageCount)").font(.system(size: 12, weight: .medium)).monospacedDigit().frame(minWidth: 58)
                .accessibilityLabel("Page \(pages.page + 1) of \(pages.pageCount)")
            SymbolButton(symbol: "chevron.right", name: "Next page", symbolSize: 13) { pages.go(to: pages.page + 1) }
                .disabled(pages.page == pages.pageCount - 1)
        }
        .foregroundStyle(Glass.ink)
        .padding(.horizontal, 5)
        .frame(height: 38)
        // Firm enough for its words to read well over a white page in dark mode too.
        .background(Glass.firm, in: Capsule())
        .glassEffect(.regular, in: .capsule)
    }
}
