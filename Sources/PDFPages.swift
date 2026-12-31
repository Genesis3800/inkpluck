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
        /// Another PDF is still being opened or drawn, past the time limit, so this one can't be opened yet.
        case busy
        /// The look for the file took too long, as when a disk or a server has stopped answering. It may still be there.
        case notAnswering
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
    /// Files are opened and pages drawn on this thread, one job at a time.
    private let thread = PDFThread()
    /// How long one job may take: opening a file, or drawing a page. Time while the Mac sleeps doesn't count, as the job
    /// is paused too.
    private let timeLimit: Duration
    /// The job on the thread, until it ends.
    @ObservationIgnored private var job: Job?
    @ObservationIgnored private var jobs = 0
    /// The jobs of each file that went past the time limit. Once another PDF has been opened, such a file's page is drawn again in
    /// full, which can hold the thread as long again. So after two such jobs the file isn't tried again until Inkpluck quits.
    @ObservationIgnored private var tooLong: [URL: Set<Int>] = [:]
    /// The file of the clip last on view, which keeps the page it last drew, so that the next visit doesn't start again.
    @ObservationIgnored private var kept: (clip: UUID, file: PDFFile)?

    private struct Job {
        let number: Int
        let url: URL
        let deadline: SuspendingClock.Instant
        /// Ends when the job's work does.
        let ended: Task<Void, Never>
    }

    init(timeLimit: Duration = .seconds(15)) {
        self.timeLimit = timeLimit
    }

    /// Opens the file that `locate` finds, on the page it was last on. `locate` gives nil when the look for the file took too long.
    func open(_ clip: UUID, locating locate: @escaping () async -> FileState?) {
        close()
        self.clip = clip
        state = .opening
        work = Task(name: "Open PDF") {
            do {
                let url: URL
                switch await locate() {
                case .available(let found)?:
                    url = found
                case .inCloud(let found)?:
                    try Task.checkCancellation()
                    state = .downloading
                    try await PDFFile.download(found)
                    url = found
                case .missing?:
                    throw PDFFile.Failure.missing
                case nil:
                    throw PDFFile.Failure.notAnswering
                }
                try Task.checkCancellation()
                let earlier = kept.flatMap { $0.clip == clip ? $0.file : nil }
                let file = try await onThread(for: url) { [thread] in try await PDFFile.open(url, keeping: earlier, on: thread) }
                kept = (clip, file)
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

    /// Closes the PDF and lets go of the file kept for the next visit, as when the window closes.
    func forget() {
        close()
        kept = nil
    }

    private func draw(_ page: Int, of file: PDFFile, for clip: UUID) async throws {
        let picture = try await onThread(for: file.url) { try await file.picture(of: page) }
        try Task.checkCancellation()
        state = .ready
        show(picture.pixels, picture.pixelsPerPoint, file.identifier(of: page, in: clip))
    }

    /// Gives `work` to the thread once the job before has ended, and waits for it up to the time limit. Nothing can stop a page
    /// that is being drawn, so a job past the limit holds the thread until it ends, which may be never. Until then its file
    /// can't be opened, and no other PDF either. Once it ends, both can be tried again. A file whose jobs went past the limit
    /// twice can't be opened at all until Inkpluck quits.
    private func onThread<Value: Sendable>(for url: URL, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard tooLong[url, default: []].count < 2 else { throw PDFFile.Failure.unreadable }
        // The job before can be one that was left, as when the pointer moved on.
        while let before = job {
            guard SuspendingClock.now < before.deadline else {
                tooLong[before.url, default: []].insert(before.number)
                throw before.url == url ? PDFFile.Failure.unreadable : PDFFile.Failure.busy
            }
            _ = try await outcome(of: before.ended, by: before.deadline)
        }
        jobs += 1
        let number = jobs, deadline = SuspendingClock.now + timeLimit, task = Task { try await work() }
        job = Job(number: number, url: url, deadline: deadline, ended: Task {
            _ = await task.result
            if job?.number == number { job = nil }
        })
        guard let result = try await outcome(of: task, by: deadline) else {
            tooLong[url, default: []].insert(number)
            throw PDFFile.Failure.unreadable
        }
        return try result.get()
    }

    /// The task's result, or nil if it hasn't ended by the deadline. The task goes on either way.
    private func outcome<Value: Sendable, Failure: Error>(of task: Task<Value, Failure>,
                                                        by deadline: SuspendingClock.Instant) async throws -> Result<Value, Failure>? {
        let (outcomes, found) = AsyncStream.makeStream(of: Result<Value, Failure>?.self)
        let waiting = Task { found.yield(await task.result) }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .suspending)
            found.yield(nil)
        }
        defer {
            waiting.cancel()
            timer.cancel()
        }
        for await outcome in outcomes { return outcome }
        // The outcomes end early only when this task is cancelled.
        throw CancellationError()
    }

    private func report(_ error: any Error) {
        // Another page or the closing of the PDF replaced this work.
        guard !Task.isCancelled else { return }
        state = switch error as? PDFFile.Failure {
        case .missing: .missing
        case .locked: .locked
        case .busy: .busy
        case .notAnswering: .notAnswering
        case .unreadable, nil: .unreadable
        }
    }
}

/// The one thread for all work on PDFs, apart from the threads that Swift shares among all tasks. Its jobs run one at a time.
private actor PDFThread {
    private let queue = DispatchSerialQueue(label: "PDF pages", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func run<Value: Sendable>(_ job: @Sendable () throws -> Value) throws -> Value { try job() }
}

/// An open PDF. PDFKit's documents belong to one thread at a time, so everything with them happens on the PDF thread.
private actor PDFFile {
    typealias Picture = (pixels: CGImage, pixelsPerPoint: CGFloat)
    enum Failure: Error { case missing, locked, unreadable, busy, notAnswering }

    nonisolated let pageCount: Int
    /// Tells a file from a later version of it, whose pages can differ.
    private nonisolated let modified: Date?
    private let document: PDFDocument
    private let access: FileAccess
    private nonisolated let thread: PDFThread
    /// The page last drawn, for the next visit.
    private var drawn: (index: Int, picture: Picture)?

    nonisolated var url: URL { access.url }
    nonisolated var unownedExecutor: UnownedSerialExecutor { thread.unownedExecutor }

    private init(_ access: FileAccess, on thread: PDFThread) throws {
        guard let document = PDFDocument(url: access.url) else {
            throw (try? access.url.checkResourceIsReachable()) == true ? Failure.unreadable : .missing
        }
        guard !document.isLocked else { throw Failure.locked }
        guard document.pageCount > 0 else { throw Failure.unreadable }
        pageCount = document.pageCount
        modified = Self.modificationDate(of: access.url)
        self.document = document
        self.access = access
        self.thread = thread
    }

    /// Opens the file on the PDF thread, or gives back `kept` if that is the same file and it hasn't changed since.
    static func open(_ url: URL, keeping kept: PDFFile?, on thread: PDFThread) async throws -> PDFFile {
        try await thread.run {
            if let kept, kept.url == url, kept.modified == Self.modificationDate(of: url) { return kept }
            return try PDFFile(FileAccess(url), on: thread)
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    /// Reading a file through a coordinator makes macOS download it first. Waiting for that doesn't need the PDF thread.
    @concurrent static func download(_ url: URL) async throws {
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
        withExtendedLifetime(access) {}
    }

    /// A page as it looks on paper, upright and on white. Its long side has 2400 to 3600 pixels: two for each point, more on
    /// a small page and fewer on a very large one. A page shorter than a point can't be opened: it holds nothing to see, and
    /// it would have more pixels per point than the zoom can take.
    func picture(of index: Int) throws -> Picture {
        if let drawn, drawn.index == index { return drawn.picture }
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
        drawn = (index, (pixels, scale))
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
            case .notAnswering: Text("This took too long. Try again.")
            case .busy:
                Text("Inkpluck is still busy with another PDF, so this one can’t open yet. Try again in a moment. If it still can’t open, quit and reopen Inkpluck.")
                    .multilineTextAlignment(.center).padding(.horizontal, 24)
            }
        }
        .controlSize(.small)
        .font(.system(size: 13))
        .foregroundStyle(Glass.quietInk)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Glass.firm)
    }
}
