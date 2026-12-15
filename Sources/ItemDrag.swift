import AppKit
import SwiftUI

/// What the window does about a dragged item: it fades once the pointer has left it, so the place to drop on can be seen.
struct WindowDrag {
    var outsideChanged: @MainActor (Bool) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var windowDrag = WindowDrag()
}

/// One item dragged out of the window, or a pin dragged to another place among the pins.
@MainActor
final class ItemDrag: NSObject, NSDraggingSource {
    private let item: ClipboardItem
    private let files: [URL]
    private let mouse: ListMouse
    private let window: NSWindow
    private var isOutside = false

    init(_ item: ClipboardItem, files: [URL], mouse: ListMouse, window: NSWindow) {
        self.item = item
        self.files = files.filter { $0.startAccessingSecurityScopedResource() }
        self.mouse = mouse
        self.window = window
    }

    /// Only a copy ever leaves, and the window's own text fields don't take one.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        moved(to: screenPoint)
        // A refused item slides back to its row. A moved pin doesn't.
        session.animatesToStartingPositionsOnCancelOrFail = mouse.pinGap == nil
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // Esc ends a drag while the button is still down, and then nothing moves.
        if NSEvent.pressedMouseButtons & 1 == 1 { mouse.pinGap = nil }
        ended(dropped: !operation.isEmpty)
    }

    func moved(to point: NSPoint) {
        let outside = !window.frame.contains(point)
        if outside != isOutside {
            isOutside = outside
            mouse.windowDrag.outsideChanged(outside)
        }
        let gap = outside || item.pin == nil ? nil : mouse.gap(for: item.id, at: point)
        if gap != mouse.pinGap { mouse.pinGap = gap }
    }

    func ended(dropped: Bool) {
        if !dropped, let gap = mouse.pinGap { mouse.model.movePin(item.id, above: gap.above) }
        mouse.pinGap = nil
        files.forEach { $0.stopAccessingSecurityScopedResource() }
        // After a drop the window closes first, so it doesn't light up once more on its way out.
        mouse.model.dragEnded(dropped: dropped)
        if isOutside { mouse.windowDrag.outsideChanged(false) }
        mouse.drag = nil
    }
}

/// What other apps receive when an item is dropped on them.
@MainActor
struct DragContents {
    private(set) var writers: [any NSPasteboardWriting] = []
    /// The copied files themselves, which stay readable while the drag lasts.
    private(set) var files: [URL] = []

    init(_ item: ClipboardItem, in model: ClipboardModel) async {
        switch item {
        case .image(let entry):
            guard let file = await PictureFile.temporary(entry, from: model.reader),
                  let png = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
            let content = NSPasteboardItem()
            content.setString(file.absoluteString, forType: .fileURL)
            content.setData(png, forType: .png)
            writers = [content]
        case .clip(let clip) where clip.kind == .files:
            files = await model.clips.fileStates(of: clip.id).compactMap(\.url)
            writers = files.map { $0 as NSURL }
        case .clip(let clip):
            guard let text = model.clips.text(of: clip.id) else { return }
            let content = NSPasteboardItem()
            content.setString(text, forType: .string)
            if clip.kind == .link, let url = ClipKind.webAddress(text) { content.setString(url.absoluteString, forType: .URL) }
            writers = [content]
        }
    }
}

extension FileState {
    fileprivate var url: URL? {
        switch self {
        case .available(let url, _), .inCloud(let url): url
        case .missing: nil
        }
    }
}

/// A picture from history as a file of its own.
@MainActor
enum PictureFile {
    /// The name macOS gives a screenshot, without the seconds.
    static func name(for date: Date) -> String {
        func text(_ format: Date.FormatString) -> String {
            date.formatted(.verbatim(format, timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        }
        let day = text("\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)")
        let time = text("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)")
        return "Screenshot \(day) at \(time).png"
    }

    /// For a drag. The app it is dropped on may read it later, so it stays until the next picture is dragged.
    static func temporary(_ entry: HistoryEntry, from reader: PanelModel) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Dragged Picture", directoryHint: .isDirectory)
        let file = folder.appending(path: name(for: entry.date))
        do {
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await reader.savePicture(entry.id, to: file)
            return file
        } catch {
            return nil
        }
    }

    /// Asks where to save a picture. The clipboard window closes first, as it would lie over the panel.
    static func save(_ entry: HistoryEntry, in model: ClipboardModel) {
        model.closeWindow()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = name(for: entry.date)
        NSApp.activate()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await model.reader.savePicture(entry.id, to: url) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }
}

/// The card under the pointer: what the item's row shows, on a small piece of glass.
struct DragCard: View {
    /// Room for the shadow.
    static let margin: CGFloat = 14
    let item: ClipboardItem

    var body: some View {
        RowLabel(item: item)
            .foregroundStyle(Glass.ink)
            .padding(.horizontal, 14).padding(.vertical, item.isImage ? 8 : 9)
            .background(Glass.firm, in: RoundedRectangle(cornerRadius: PanelMetrics.rowRadius))
            .background(Glass.window, in: RoundedRectangle(cornerRadius: PanelMetrics.rowRadius))
            .overlay { RoundedRectangle(cornerRadius: PanelMetrics.rowRadius).strokeBorder(Glass.line, lineWidth: 0.5) }
            .compositingGroup()
            .shadow(color: .black.opacity(0.22), radius: 7, y: 3)
            .padding(Self.margin)
    }

    @MainActor
    static func image(of item: ClipboardItem, colorScheme: ColorScheme, scale: CGFloat) -> NSImage? {
        let renderer = ImageRenderer(content: DragCard(item: item).environment(\.colorScheme, colorScheme))
        renderer.proposedSize = ProposedViewSize(width: PanelMetrics.listWidth, height: nil)
        renderer.scale = scale
        return renderer.nsImage
    }
}
