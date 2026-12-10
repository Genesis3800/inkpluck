import AppKit
import Synchronization
import UniformTypeIdentifiers

/// The everyday loop: copy screenshots, open them, go back to one, and clean up.
@MainActor
enum HistoryFlowChecks {
    static func run(directory: URL) async throws {
        try await checkReopening(directory: directory.appending(path: "reopen"))
    }

    private static func checkReopening(directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let documents = Counter()
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), recognizeDocument: { _ in
            documents.add()
            return DocumentLayout()
        })
        model.startHistory()
        let amber = try await copy("AMBER HARBOR", to: board, in: model)
        let violet = try await copy("VIOLET CANYON", to: board, in: model)
        try await waitUntil("background indexing") { model.historySearch?.indexedCount == 2 }
        model.opened()
        try await waitUntil("initial image") { model.result?.document != nil }

        for (id, text) in [(amber, "AMBER HARBOR"), (violet, "VIOLET CANYON")] {
            let repeated = try await open(id, in: model)
            try check(!repeated && model.result?.analysis.transcript.contains(text) == true,
                      "\(text) opens with the text already read for search")
            try await waitUntil("document for " + text) { model.result?.document != nil }
        }
        let recognized = documents.count
        let repeated = try await open(amber, in: model)
        try check(!repeated && model.result?.fragmentMap != nil && model.result?.document != nil && documents.count == recognized,
                  "Going back to a screenshot reuses its text, characters and tables")
        guard let box = model.result?.fragmentMap?.firstTextBounds,
              let word = model.result?.fragmentMap?.word(at: CGPoint(x: box.minX + 12, y: box.midY)) else {
            throw CheckFailure("Reopened screenshot lost its characters.")
        }
        try check(word.text == "AMBER", "Reused character positions still belong to the screenshot on display")

        // Neither image is in history yet, so both start reading characters alongside their text.
        for text in ["COPPER MEADOW", "SILVER LAGOON"] {
            model.paste([NSItemProvider(item: try screenshot(text) as NSData, typeIdentifier: UTType.png.identifier)])
            if text.hasPrefix("COPPER") {
                try await waitUntil("first pasted image to start reading") { if case .recognizing = model.phase { true } else { false } }
            }
        }
        try await waitUntil("replacement image") { model.result?.analysis.transcript.contains("SILVER") == true && model.result?.fragmentMap != nil }
        let map = model.result?.fragmentMap
        let first = map?.firstTextBounds.flatMap { map?.word(at: CGPoint(x: $0.minX + 12, y: $0.midY)) }
        try check(first?.text == "SILVER", "Replacing an image while it is being read keeps only the newer one's characters")
        await model.finishHistory()
    }

    /// Opens a saved image and reports whether its text had to be read again.
    private static func open(_ id: UUID, in model: PanelModel) async throws -> Bool {
        var recognized = false
        model.selectHistory(id)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.activeHistoryID != id || !model.canCopyAll {
            if case .recognizing = model.phase { recognized = true }
            guard ContinuousClock.now < deadline else { throw CheckFailure("Timed out opening a saved image.") }
            try await Task.sleep(for: .milliseconds(1))
        }
        return recognized
    }

    private static func copy(_ text: String, to board: NSPasteboard, in model: PanelModel) async throws -> UUID {
        let known = Set(model.historyEntries.map(\.id))
        board.clearContents()
        guard board.setData(try screenshot(text), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
        try await waitUntil("capture of " + text) { model.historyEntries.first.map { !known.contains($0.id) } == true }
        return model.historyEntries[0].id
    }

    private static func screenshot(_ text: String) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 200, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Could not draw a screenshot.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 200).fill()
        (text as NSString).draw(at: NSPoint(x: 40, y: 70), withAttributes: [
            .font: NSFont.systemFont(ofSize: 48, weight: .medium), .foregroundColor: NSColor.black
        ])
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not encode a screenshot.") }
        return png
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }
}
