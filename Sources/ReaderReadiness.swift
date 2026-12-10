import CoreGraphics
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
        let priority: UInt8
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
        await withCheckedContinuation { waiting.append(Waiter(priority: priority.rawValue, turn: turn, continuation: $0)) }
        return turn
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
        return try await ImageAnalyzer().analyze(pixels, orientation: .up, configuration: .init(.text)).transcript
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
                    if claim() { continuation.resume(returning: .finished(result)) }
                }
                let timer = Task {
                    try? await clock.sleep(seconds: seconds)
                    guard claim() else { return }
                    continuation.resume(returning: Task.isCancelled ? .finished(.failure(CancellationError())) : .timedOut)
                }
                started.withLock { $0 = [worker, timer] }
                // The caller may have been cancelled before the two tasks existed.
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
        /// Deletes the prepared models from the app's own caches folder.
        var discardPreparation: @Sendable () throws -> Void
        /// The macOS build, which decides whether an earlier preparation still holds.
        var currentBuild: @Sendable () -> String?
        var rememberedBuild: @MainActor () -> String?
        var remember: @MainActor (String?) -> Void
    }

    static let preparationLimit: Double = 300
    static let slowFirstUse: Double = 5

    /// Whether images can be read with the document reader. Until then, Live Text stands in at once.
    private(set) var isReady: Bool
    /// Called when the reader becomes ready, or stops being ready.
    @ObservationIgnored var onChange: (() -> Void)?

    private let steps: Steps
    private let clock: any ReadingClock
    private let log = Logger(subsystem: "local.pictexter.PicTexter", category: "reading")
    private var preparing: Task<Void, Never>?
    /// A preparation that failed or took too long is tried again when the app next starts or an image is opened.
    private var retryWhenOpened = false
    /// Ready because this macOS build was prepared well before. The first use after launch shows whether that still holds.
    private var trustedFromBefore: Bool
    private var measuredFirstUse = false
    /// How many bad preparations were discarded since launch.
    private(set) var repairs = 0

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
                    steps.remember(steps.currentBuild())
                    finish(ready: true)
                    return
                case .finished(.success(true)):
                    bad += 1
                    log.error("The document reader was prepared badly (\(bad, privacy: .public) in a row)")
                    if bad >= 3 {
                        // Use the last preparation until the next launch.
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

    private func finish(ready: Bool) {
        preparing = nil
        let changed = isReady != ready
        isReady = ready
        if changed || ready { onChange?() }
    }
}

extension ReaderReadiness.Steps {
    /// Remembered next to the prepared models in the app's own caches folder. If macOS clears its caches, for example when
    /// storage runs very low, the reader is prepared and checked again.
    static let preparedBuildFile = "Inkpluck document reader build.txt"

    @MainActor static var system: Self {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: preparedBuildFile)
        return Self(losesText: { try await ReadingTurns.shared.run { try await DocumentReaderPreparation.losesText() } },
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
    static func discardPreparedModels(in caches: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first) throws {
        guard let caches else { return }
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
