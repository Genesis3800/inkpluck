import CoreGraphics
import CoreImage
import CoreText
import Darwin
import Foundation
import os
import Synchronization
import Vision
import VisionKit

/// Time for the reading rules. Tests replace it so they never wait.
protocol ReadingClock: Sendable {
    /// Seconds since a fixed moment.
    var now: Double { get }
    func sleep(seconds: Double) async throws
}

struct SystemReadingClock: ReadingClock {
    var now: Double { ProcessInfo.processInfo.systemUptime }
    func sleep(seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
}

/// The readers that the app uses. Tests replace them with slow, failing and never-finishing ones.
struct TextReaders: Sendable {
    var document: @Sendable (CGImage) async throws -> TextReading
    /// Nil on a Mac without Live Text. The app still works, just without a backup.
    var liveText: (@Sendable (CGImage) async throws -> String)?
    var clock: any ReadingClock

    @MainActor static var system: TextReaders {
        let document: @Sendable (CGImage) async throws -> TextReading = { pixels in
            try await ReadingTurns.shared.run { try await DocumentReader.read(pixels) }
        }
        var liveText: (@Sendable (CGImage) async throws -> String)?
        if ImageAnalyzer.isSupported { liveText = { try await LiveTextReader.read($0) } }
        return TextReaders(document: document, liveText: liveText, clock: SystemReadingClock())
    }
}

/// Vision gives slightly different results, such as which lines form a paragraph, when two document readings run at the same
/// time. So the app reads one image at a time, as the research measured it; the strips of one large image are still read
/// together. A reading someone is waiting for goes before background readings that haven't started, and a reading that
/// takes longer than two minutes stops holding up the others.
actor ReadingTurns {
    static let shared = ReadingTurns()

    private struct Waiter {
        var priority: UInt8
        let turn: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let limit: Duration
    private var holder: Int?
    private var waiting: [Waiter] = []
    private var turns = 0

    init(limit: Duration = .seconds(120)) {
        self.limit = limit
    }

    nonisolated func run<Value: Sendable>(_ work: @Sendable () async throws -> Value) async throws -> Value {
        let turn = await take(priority: Task.currentPriority)
        let limit = limit
        let release = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self.give(turn)
        }
        defer { release.cancel() }
        do {
            let value = try await work()
            await give(turn)
            return value
        } catch {
            await give(turn)
            throw error
        }
    }

    private func take(priority: TaskPriority) async -> Int {
        turns += 1
        let turn = turns
        guard holder != nil else {
            holder = turn
            return turn
        }
        // An image someone opens while its background reading waits here raises that reading's priority. It then goes first.
        await withTaskPriorityEscalationHandler {
            await withCheckedContinuation { waiting.append(Waiter(priority: priority.rawValue, turn: turn, continuation: $0)) }
        } onPriorityEscalated: { _, raised in
            Task { await self.raise(turn, to: raised) }
        }
        return turn
    }

    private func raise(_ turn: Int, to priority: TaskPriority) {
        guard let index = waiting.firstIndex(where: { $0.turn == turn }), waiting[index].priority < priority.rawValue else { return }
        waiting[index].priority = priority.rawValue
    }

    private func give(_ turn: Int) {
        guard holder == turn else { return }
        // The most urgent first, and the earliest among equals.
        guard let next = waiting.indices.max(by: { (waiting[$0].priority, -waiting[$0].turn) < (waiting[$1].priority, -waiting[$1].turn) }) else {
            holder = nil
            return
        }
        let waiter = waiting.remove(at: next)
        holder = waiter.turn
        waiter.continuation.resume()
    }
}

enum LiveTextReader {
    @concurrent
    static func read(_ pixels: CGImage) async throws -> String {
        try Task.checkCancellation()
        let text = try await ImageAnalyzer().analyze(pixels, orientation: .up, configuration: .init(.text)).transcript
        // As the document reader does, a picture that can be seen through and shows no text is read once more on white.
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let paper = pixels.drawnOnWhite() else { return text }
        return try await read(paper)
    }
}

/// The outcome of work that may never finish: its result, or a timeout. The work itself carries on after a timeout.
enum Deadline {
    enum Outcome<Value: Sendable>: Sendable {
        case finished(Result<Value, any Error>)
        case timedOut
    }

    /// Cancelling the caller cancels the work and returns at once with a cancellation error.
    static func run<Value: Sendable>(seconds: Double, clock: any ReadingClock,
                                     _ work: @escaping @Sendable () async throws -> Value) async -> Outcome<Value> {
        let once = Mutex(false)
        func claim() -> Bool { once.withLock { taken in defer { taken = true }; return !taken } }
        let started = Mutex<[Task<Void, Never>]>([])
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<Value>, Never>) in
                let worker = Task {
                    let result: Result<Value, any Error>
                    do { result = .success(try await work()) } catch { result = .failure(error) }
                    guard claim() else { return }
                    continuation.resume(returning: .finished(result))
                    // The timer has nothing left to guard.
                    for task in started.withLock({ $0 }).dropFirst() { task.cancel() }
                }
                let timer = Task {
                    try? await clock.sleep(seconds: seconds)
                    guard claim() else { return }
                    continuation.resume(returning: Task.isCancelled ? .finished(.failure(CancellationError())) : .timedOut)
                }
                started.withLock { $0 = [worker, timer] }
                // The work may have finished, or the caller been cancelled, before the two tasks existed.
                if once.withLock({ $0 }) { timer.cancel() }
                if Task.isCancelled { worker.cancel(); timer.cancel() }
            }
        } onCancel: {
            for task in started.withLock({ $0 }) { task.cancel() }
        }
    }
}

/// macOS prepares the document reader the first time an app uses it, which takes most of a minute. It does so again after a
/// macOS update or when storage runs very low. Sometimes it prepares it badly, and some single lines then come back empty or
/// garbled until it is prepared again. This checks each new preparation and repairs a bad one.
@MainActor
final class ReaderReadiness {
    struct Steps: Sendable {
        /// Prepares the reader if needed, then reads eight single lines. True when the preparation loses text.
        var losesText: @Sendable () async throws -> Bool
        /// Reads a few small pages as the app reads images, so macOS compiles the models the eight lines don't use.
        var warmUp: @Sendable () async throws -> Void = {}
        /// Deletes the prepared models from the app's own caches folder.
        var discardPreparation: @Sendable () throws -> Void
        /// The macOS build, which decides whether an earlier preparation still holds.
        var currentBuild: @Sendable () -> String?
        var rememberedBuild: @MainActor () -> String?
        var remember: @MainActor (String?) -> Void
    }

    static let preparationLimit: Double = 300
    /// The warm-up has a limit of its own. A warm-up that fails or takes longer still leaves the reader ready.
    static let warmUpLimit: Double = 120
    static let slowFirstUse: Double = 5
    /// Built once at launch, in the background, rather than inside the first reading.
    private static let letterFonts = Task.detached(priority: .utility) { _ = LetterFonts.installed }

    /// Whether images can be read with the document reader. Until then, Live Text stands in at once.
    private(set) var isReady: Bool
    /// Called when readiness changes or a preparation finishes, including a failed first preparation.
    var onChange: (() -> Void)?

    private let steps: Steps
    private let clock: any ReadingClock
    private let log = Logger(subsystem: "local.inkpluck.Inkpluck", category: "reading")
    private var preparing: Task<Void, Never>?
    /// A preparation that failed or took too long is tried again when the app next starts or an image is opened.
    private var retryWhenOpened = false
    /// Ready because this macOS build was prepared well before. The first use after launch shows whether that still holds.
    private var trustedFromBefore: Bool
    private var measuredFirstUse = false
    /// How many bad preparations were discarded since launch.
    private(set) var repairs = 0
    /// How many preparations ended with a reader in use since launch.
    private(set) var preparations = 0

    init(steps: Steps, clock: any ReadingClock) {
        self.steps = steps
        self.clock = clock
        let current = steps.currentBuild()
        let ready = current != nil && steps.rememberedBuild() == current
        isReady = ready
        trustedFromBefore = ready
    }

    var isPreparing: Bool { preparing != nil }

    func start() {
        _ = Self.letterFonts
        if !isReady { prepare() }
    }

    /// An image was opened. A preparation that failed earlier gets another chance.
    func imageOpened() {
        guard retryWhenOpened, preparing == nil else { return }
        retryWhenOpened = false
        prepare()
    }

    /// The first reading after launch took this long. If macOS prepared the reader anew, test the new preparation.
    func noteFirstUse(seconds: Double) {
        guard !measuredFirstUse else { return }
        measuredFirstUse = true
        guard trustedFromBefore, seconds > Self.slowFirstUse else { return }
        trustedFromBefore = false
        prepare(keepingReady: true)
    }

    private func prepare(keepingReady: Bool = false) {
        guard preparing == nil else { return }
        if !keepingReady, isReady {
            isReady = false
            onChange?()
        }
        let steps = steps, clock = clock
        preparing = Task { [weak self] in
            var bad = 0
            while true {
                let outcome = await Deadline.run(seconds: Self.preparationLimit, clock: clock) { try await steps.losesText() }
                guard let self else { return }
                switch outcome {
                case .finished(.success(false)):
                    await warmUp()
                    steps.remember(steps.currentBuild())
                    preparations += 1
                    finish(ready: true)
                    return
                case .finished(.success(true)):
                    bad += 1
                    log.error("The document reader was prepared badly (\(bad, privacy: .public) in a row)")
                    if bad >= 3 {
                        // Use the last preparation until the next launch.
                        preparations += 1
                        finish(ready: true)
                        return
                    }
                    if isReady {
                        isReady = false
                        onChange?()
                    }
                    repairs += 1
                    try? steps.discardPreparation()
                case .finished(.failure), .timedOut:
                    log.error("Preparing the document reader failed or took too long")
                    retryWhenOpened = true
                    finish(ready: false)
                    return
                }
            }
        }
    }

    /// The check reads single lines only. macOS compiles the reader's other models the first time a reading needs them, which
    /// took 16 to 20 s each inside real readings. Reading a few pages with the app's own settings compiles them here instead.
    private func warmUp() async {
        let steps = steps
        switch await Deadline.run(seconds: Self.warmUpLimit, clock: clock, { try await steps.warmUp() }) {
        case .finished(.success): break
        case .finished(.failure): log.error("Warming up the document reader failed")
        case .timedOut: log.error("Warming up the document reader took too long")
        }
    }

    private func finish(ready: Bool) {
        preparing = nil
        isReady = ready
        onChange?()
    }
}

extension ReaderReadiness.Steps {
    /// Remembered next to the prepared models in the app's own caches folder. If macOS clears its caches, for example when
    /// storage runs very low, the reader is prepared and checked again.
    static let preparedBuildFile = "Inkpluck document reader build.txt"

    @MainActor static var system: Self {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: preparedBuildFile)
        return Self(losesText: { try await ReadingTurns.shared.run { try await DocumentReaderPreparation.losesText() } },
                    warmUp: { try await DocumentReaderPreparation.warmUp() },
                    discardPreparation: { try DocumentReaderPreparation.discardPreparedModels() },
                    currentBuild: { DocumentReaderPreparation.macOSBuild },
                    rememberedBuild: {
                        guard let file, let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
                        let build = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return build.isEmpty ? nil : build
                    },
                    remember: { build in
                        guard let file, let build else { return }
                        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? Data(build.utf8).write(to: file, options: .atomic)
                    })
    }
}

/// The test from research/readers-2026-12-10/CheckApp/Preparation.swift, and the repair it calls for.
enum DocumentReaderPreparation {
    /// The macOS build number, such as 26B131.
    static var macOSBuild: String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
        let build = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return build.isEmpty ? nil : build
    }

    /// Sometimes macOS replaces the model for one line length with another. Single lines of that length then come back empty
    /// or garbled until the reader is prepared again. These eight lengths exposed all 4 bad preparations in the research and
    /// none of the 11 good ones. Takes about a second once the reader is prepared.
    @concurrent
    static func losesText() async throws -> Bool {
        let words = """
            The quick brown fox jumps over the lazy dog while seven wizards quietly mix a jug of bad liquor and pack my box with five \
            dozen more of them before the cold winter evening ends in the old harbour town near the sea and nobody sees the small boat leave
            """.split(separator: " ").map(String.init)
        for count in [13, 14, 18, 19, 34, 39, 40, 42] {
            try Task.checkCancellation()
            let line = Array(words.prefix(count))
            guard let picture = picture(of: line.joined(separator: " ")) else { continue }
            var request = RecognizeDocumentsRequest()
            request.textRecognitionOptions.minimumTextHeightFraction = DocumentReader.smallestText
            let found = try await request.perform(on: picture, orientation: .up)
                .flatMap { $0.document.text.transcript.split { !$0.isLetter }.map(String.init) }
            // One misread word is normal. A mixed-up model loses nearly all of them.
            if Set(line).intersection(found).count * 2 < Set(line).count { return true }
        }
        return false
    }

    /// Reads small pages as the app reads images: two paragraphs that wrap, in two text sizes, a table and a QR code, then a
    /// line in Arabic and one in Devanagari script, and looks for codes in the first page as large images do. The reader picks
    /// a model for each line by the look of its script, and sometimes sends lines of an English screenshot to the Arabic or
    /// Devanagari one. Each of those took 16 to 20 s to compile inside the first reading that needed it. Each page takes a
    /// reading turn of its own, so an image opened during a warm-up is read after the page in progress.
    @concurrent
    static func warmUp(turns: ReadingTurns = .shared) async throws {
        let pages = warmUpPages()
        for page in pages {
            try Task.checkCancellation()
            _ = try await turns.run { try await DocumentReader.read(page) }
        }
        if let first = pages.first { _ = try await turns.run { try await DocumentReader.codes(in: first) } }
    }

    static func warmUpPages() -> [CGImage] {
        // On a page of its own, so that the reader looks at the line by itself.
        func line(_ text: String) -> CGImage? {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 1000, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1000, height: 200))
            let font = NSAttributedString.Key(kCTFontAttributeName as String)
            let attributed = NSAttributedString(string: text, attributes: [font: CTFontCreateWithName("Helvetica" as CFString, 36, nil)])
            context.textPosition = CGPoint(x: 40, y: 80)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            return context.makeImage()
        }
        return [harbourPage(), line("سوق الميناء القديم يفتح مبكرا في أيام الأسبوع"), line("पुराने बंदरगाह का बाज़ार सप्ताह में जल्दी खुलता है")]
            .compactMap { $0 }
    }

    private static func harbourPage() -> CGImage? {
        let width = 1000, height = 1100
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        func text(_ string: String, size: CGFloat, in rect: CGRect) {
            let attributed = NSAttributedString(string: string, attributes: [fontKey: CTFontCreateWithName("Helvetica" as CFString, size, nil)])
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0),
                                                 CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, context)
        }
        // CoreGraphics counts from the bottom.
        text("Harbour market opening hours", size: 40, in: CGRect(x: 50, y: 1000, width: 900, height: 60))
        text("The market by the old harbour opens early on weekdays and stays open late on Fridays, when the fishermen bring in the " +
             "last boats of the week and the bakers sell what is left of the bread.", size: 26, in: CGRect(x: 50, y: 820, width: 900, height: 170))
        text("Visitors can find the full timetable and a map of the stalls at harbourmarket.example.com before they come.",
             size: 34, in: CGRect(x: 50, y: 640, width: 900, height: 170))
        let rows = [["Day", "Opens", "Closes"], ["Monday", "7:00", "18:00"], ["Friday", "6:30", "21:00"]]
        let table = CGRect(x: 50, y: 330, width: 600, height: 270)
        context.setStrokeColor(CGColor(gray: 0, alpha: 1))
        context.setLineWidth(2)
        for k in 0...3 {
            let x = table.minX + CGFloat(k) * table.width / 3, y = table.minY + CGFloat(k) * table.height / 3
            context.strokeLineSegments(between: [CGPoint(x: x, y: table.minY), CGPoint(x: x, y: table.maxY),
                                                 CGPoint(x: table.minX, y: y), CGPoint(x: table.maxX, y: y)])
        }
        for (row, cells) in rows.enumerated() {
            for (column, cell) in cells.enumerated() {
                text(cell, size: 30, in: CGRect(x: table.minX + CGFloat(column) * 200 + 20, y: table.maxY - CGFloat(row + 1) * 90 + 10,
                                               width: 170, height: 60))
            }
        }
        let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://harbourmarket.example.com/map".utf8)])
        if let output = code?.outputImage, let picture = CIContext().createCGImage(output, from: output.extent) {
            context.interpolationQuality = .none
            context.draw(picture, in: CGRect(x: 50, y: 40, width: 250, height: 250))
        }
        return context.makeImage()
    }

    private static func picture(of text: String) -> CGImage? {
        let font = NSAttributedString.Key(kCTFontAttributeName as String)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [font: CTFontCreateWithName("Helvetica" as CFString, 32, nil)]))
        let width = Int(CTLineGetTypographicBounds(line, nil, nil, nil)) + 40
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 60))
        context.textPosition = CGPoint(x: 20, y: 19)
        CTLineDraw(line, context)
        return context.makeImage()
    }

    /// macOS keeps the prepared models in the app's own caches folder as com.apple.e5rt.e5bundlecache. Deleting them makes it
    /// prepare the reader again, without restarting the app. Only a folder with exactly that name, in the app's own caches
    /// folder or one level down in a folder named after this app, is removed. Other apps' folders are never looked at.
    static func discardPreparedModels() throws {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let name = "com.apple.e5rt.e5bundlecache"
        // Unsandboxed builds keep it in a folder named after the bundle or the program.
        let owners = [Bundle.main.bundleIdentifier, ProcessInfo.processInfo.processName]
            .compactMap { $0 }.filter { !$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." }
        var targets = [caches.appending(path: name, directoryHint: .isDirectory)]
        for owner in Set(owners) { targets.append(caches.appending(path: owner, directoryHint: .isDirectory).appending(path: name, directoryHint: .isDirectory)) }
        for target in targets where FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }
}
