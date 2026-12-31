import CryptoKit
import PDFKit
import SwiftUI

/// The pages of one copied PDF, shown in the reader one at a time.
@MainActor
@Observable
final class PDFPages {
    enum State: Equatable {
        case closed, opening
        /// The file is still in iCloud.
        case downloading
        case ready, missing, locked, unreadable
    }
    private(set) var state: State = .closed
    private(set) var clip: UUID?
    private(set) var pageCount = 0
    /// Starts at 0.
    private(set) var page = 0

    /// Shows a page's picture in the reader. The identifier stays the same for the same page of the same file.
    @ObservationIgnored var show: (_ pixels: CGImage, _ pixelsPerPoint: CGFloat, _ id: UUID) -> Void = { _, _, _ in }
    /// The PDF was closed, so the reader lets go of its pages.
    @ObservationIgnored var hide: () -> Void = {}

    @ObservationIgnored private var file: PDFFile?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The page each PDF was last on, until Inkpluck quits.
    @ObservationIgnored private var lastPages: [UUID: Int] = [:]

    /// Opens the file that `locate` finds, on the page it was last on.
    func open(_ clip: UUID, locating locate: @escaping () async -> FileState) {
        close()
        self.clip = clip
        state = .opening
        work = Task(name: "Open PDF") {
            do {
                let file: PDFFile
                switch await locate() {
                case .available(let url):
                    file = try await PDFFile.open(url)
                case .inCloud(let url):
                    try Task.checkCancellation()
                    state = .downloading
                    file = try await PDFFile.download(url)
                case .missing:
                    throw PDFFile.Failure.missing
                }
                try Task.checkCancellation()
                self.file = file
                pageCount = file.pageCount
                page = min(lastPages[clip] ?? 0, file.pageCount - 1)
                try await draw(page, of: file, for: clip)
            } catch {
                report(error)
            }
        }
    }

    /// Does nothing before the first page and after the last.
    func go(to page: Int) {
        guard let file, let clip, page != self.page, (0..<pageCount).contains(page) else { return }
        self.page = page
        lastPages[clip] = page
        work?.cancel()
        work = Task(name: "Draw PDF page") {
            do { try await draw(page, of: file, for: clip) } catch { report(error) }
        }
    }

    func close() {
        work?.cancel()
        work = nil
        file = nil
        clip = nil
        pageCount = 0
        page = 0
        guard state != .closed else { return }
        state = .closed
        hide()
    }

    private func draw(_ page: Int, of file: PDFFile, for clip: UUID) async throws {
        let picture = try await file.picture(of: page)
        try Task.checkCancellation()
        state = .ready
        show(picture.pixels, picture.pixelsPerPoint, file.identifier(of: page, in: clip))
    }

    private func report(_ error: any Error) {
        // Another page or the closing of the PDF replaced this work.
        guard !Task.isCancelled else { return }
        state = switch error as? PDFFile.Failure {
        case .missing: .missing
        case .locked: .locked
        case .unreadable, nil: .unreadable
        }
    }
}

/// An open PDF. PDFKit's documents belong to one thread at a time, so this actor does everything with them, off the main thread.
private actor PDFFile {
    enum Failure: Error { case missing, locked, unreadable }

    nonisolated let pageCount: Int
    /// Tells a file from a later version of it, whose pages can differ.
    private nonisolated let modified: Date?
    private let document: PDFDocument
    private let access: FileAccess

    private init(_ access: FileAccess) throws {
        try Task.checkCancellation()
        guard let document = PDFDocument(url: access.url) else {
            throw (try? access.url.checkResourceIsReachable()) == true ? Failure.unreadable : .missing
        }
        guard !document.isLocked else { throw Failure.locked }
        guard document.pageCount > 0 else { throw Failure.unreadable }
        pageCount = document.pageCount
        modified = try? FileManager.default.attributesOfItem(atPath: access.url.path)[.modificationDate] as? Date
        self.document = document
        self.access = access
    }

    @concurrent static func open(_ url: URL) async throws -> PDFFile { try PDFFile(FileAccess(url)) }

    /// Reading a file through a coordinator makes macOS download it first.
    @concurrent static func download(_ url: URL) async throws -> PDFFile {
        let access = FileAccess(url)
        // Any thread may cancel a coordinator.
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                coordinator.coordinate(with: [.readingIntent(with: url)], queue: OperationQueue()) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
        return try PDFFile(access)
    }

    /// A page as it looks on paper, upright and on white. Its long side has 2400 to 3600 pixels: two for each point, more on
    /// a small page and fewer on a very large one. A page shorter than a point can't be opened: it holds nothing to see, and
    /// it would have more pixels per point than the zoom can take.
    func picture(of index: Int) throws -> (pixels: CGImage, pixelsPerPoint: CGFloat) {
        try Task.checkCancellation()
        guard let page = document.page(at: index) else { throw Failure.unreadable }
        let box = page.bounds(for: .cropBox).size
        let size = page.rotation % 180 == 0 ? box : CGSize(width: box.height, height: box.width)
        let longSide = max(size.width, size.height)
        guard longSide >= 1, longSide.isFinite else { throw Failure.unreadable }
        let scale = min(max(2 * longSide, 2400), 3600) / longSide
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, Int((size.width * scale).rounded())),
                                      height: max(1, Int((size.height * scale).rounded())), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.unreadable }
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let pixels = context.makeImage() else { throw Failure.unreadable }
        return (pixels, scale)
    }

    /// The same each time for the same page of the same version of the file.
    nonisolated func identifier(of index: Int, in clip: UUID) -> UUID {
        let name = "\(clip) \(modified?.timeIntervalSinceReferenceDate ?? 0) \(index)"
        return SHA256.hash(data: Data(name.utf8)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// Access to a file outside Inkpluck's own folder, for as long as this exists.
private final class FileAccess: Sendable {
    let url: URL
    private let granted: Bool

    init(_ url: URL) {
        self.url = url
        granted = url.startAccessingSecurityScopedResource()
    }

    deinit { if granted { url.stopAccessingSecurityScopedResource() } }
}

/// Previous page, "1 of 14" and next page, over the bottom of the picture.
struct PDFPageControls: View {
    let pages: PDFPages

    var body: some View {
        if pages.pageCount > 1 {
            HStack(spacing: 2) {
                SymbolButton(symbol: "chevron.left", name: "Previous Page") { pages.go(to: pages.page - 1) }
                    .disabled(pages.page == 0)
                Text("\(pages.page + 1) of \(pages.pageCount)")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .frame(minWidth: 58)
                    .accessibilityLabel(position)
                SymbolButton(symbol: "chevron.right", name: "Next Page") { pages.go(to: pages.page + 1) }
                    .disabled(pages.page == pages.pageCount - 1)
            }
            .foregroundStyle(Glass.ink)
            .padding(.horizontal, 5)
            .frame(height: 38)
            .background(Glass.firm)
            .modifier(GlassSurface(radius: 19))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 4)
            .onChange(of: pages.page) { AccessibilityNotification.Announcement(position).post() }
        }
    }

    private var position: String { "Page \(pages.page + 1) of \(pages.pageCount)" }
}

/// What the pane shows while a PDF has no page to show.
struct PDFStateView: View {
    let pages: PDFPages

    var body: some View {
        VStack(spacing: 10) {
            switch pages.state {
            case .closed, .ready: EmptyView()
            case .opening: ProgressView().accessibilityLabel("Opening")
            case .downloading:
                ProgressView()
                Text("Downloading from iCloud…")
            case .missing: Text("File missing")
            case .locked: Text("This PDF needs a password")
            case .unreadable: Text("This PDF can’t be opened")
            }
        }
        .controlSize(.small)
        .font(.system(size: 13))
        .foregroundStyle(Glass.quietInk)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Glass.firm)
    }
}
