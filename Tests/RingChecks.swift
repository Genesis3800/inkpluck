import AppKit
import SwiftUI

/// The progress ring beside the zoom buttons, and the panel switching images in one step.
@MainActor
enum RingChecks {
    static func run(directory: URL) async throws {
        try checkShape()
        try await checkEveryLoadEnds(directory.appending(path: "ends"))
        try await checkClicksAndPanel(directory.appending(path: "clicks"))
        try await checkBackToPreparing(directory.appending(path: "back"))
        try await checkWorkWhileRunning(directory.appending(path: "work"))
        try await checkTranscriptWhileLoading(directory.appending(path: "transcript"))
        try await checkButtonsStayPut(directory.appending(path: "buttons"))
        try await checkLooks(directory.appending(path: "looks"))
        try await checkFailureWhileSwitching(directory.appending(path: "failure-while-switching"))
        try await checkDragAcrossSwitch(directory.appending(path: "drag-across-switch"))
        try await checkTypingWhileRestoring(directory.appending(path: "typing"))
        try await checkUpdateClosesConfirmation(directory.appending(path: "update"))
    }

    // MARK: The ring's shape over time

    private static func checkShape() throws {
        for estimate in [0.1, 0.5, 1.4, 3] {
            let load = LoadProgress(started: 0, estimate: estimate)
            var last = -1.0, smooth = true
            for step in 0...300 {
                let shape = RingShape.at(Double(step) / 100, of: load, reduceMotion: false)
                if shape.length < last - 0.000_001 || shape.turn != 0 { smooth = false }
                last = shape.length
            }
            try check(smooth && last < 0.93, "For three seconds the ring fills without moving back and stops short of the top (estimate \(estimate) s)")
        }
        let load = LoadProgress(started: 0, estimate: 0.6)
        var head = -1.0, steady = true, previous = RingShape.at(2.99, of: load, reduceMotion: false)
        for step in 300...420 {
            let shape = RingShape.at(Double(step) / 100, of: load, reduceMotion: false)
            let position = shape.turn + shape.length
            if position < head - 0.000_001 || abs(shape.length - previous.length) > 0.03 || shape.opacity != 1 { steady = false }
            head = position
            previous = shape
        }
        try check(steady && RingShape.at(4.2, of: load, reduceMotion: false).length < 0.3,
                  "After three seconds it changes smoothly into a spinning ring that never turns back")
        for ready in [2.95, 3.0, 3.25] {
            var finished = load
            finished.finished = ready
            let before = RingShape.at(ready, of: load, reduceMotion: false), after = RingShape.at(ready, of: finished, reduceMotion: false)
            var grows = true, length = after.length
            for step in 1...16 {
                let shape = RingShape.at(ready + Double(step) / 100, of: finished, reduceMotion: false)
                if shape.length < length - 0.000_001 { grows = false }
                length = shape.length
            }
            let ends = finished.ends ?? 0
            try check(abs(before.length - after.length) < 0.000_001 && abs(before.turn - after.turn) < 0.000_001 && grows &&
                      RingShape.at(ready + LoadProgress.closing, of: finished, reduceMotion: false).length > 0.999 &&
                      RingShape.at(ends, of: finished, reduceMotion: false).opacity < 0.001,
                      "Ready at \(ready) s, it closes from where it was into a full ring and fades out")
        }
        var quick = LoadProgress(started: 0, estimate: 0.1)
        quick.finished = 0.01
        try check(RingShape.at(0.34, of: quick, reduceMotion: false).opacity > 0.999 && (quick.ends ?? 0) <= LoadProgress.shortest + LoadProgress.fading + 0.001,
                  "A load that is ready at once still shows one smooth ring for 0.35 seconds")
        let still = (300...700).map { RingShape.at(Double($0) / 100, of: load, reduceMotion: true) }
        try check(still.allSatisfy { $0.turn == 0 && abs($0.length - still[0].length) < 0.000_001 } &&
                  (still.map(\.opacity).min() ?? 1) < 0.65 && (still.map(\.opacity).max() ?? 0) > 0.99,
                  "With Reduce Motion it stays still and slowly dims and brightens instead of spinning")
    }

    // MARK: Every load shows one ring, and it always ends

    private static func checkEveryLoadEnds(_ root: URL) async throws {
        // Saved reading: ready at once.
        let saved = try await ReadingStage(root.appending(path: "saved"), images: 1)
        try await saved.open(0)
        saved.document.answer(with: saved.reading(0))
        try await waitUntil("saved first") { saved.model.result?.fragmentMap != nil && saved.model.loadProgress == nil }
        await saved.finish()
        let again = try await ReadingStage(root.appending(path: "saved"), images: 0)
        try await again.open(0)
        let quickRing = again.model.loadProgress?.id
        try await waitUntil("quick ring ends") { again.model.loadProgress == nil }
        try check(quickRing != nil && again.document.calls == 0, "Opening a saved image shows one short ring, which ends")
        await again.finish()

        // New image: ends with the document reader's result, with or without text.
        let fresh = try await ReadingStage(root.appending(path: "fresh"), images: 2)
        try await fresh.open(0)
        let first = fresh.model.loadProgress?.id
        try check(fresh.model.isPreparingImage, "A new image starts the ring")
        fresh.document.answer(with: .empty(size: fresh.size(0)))
        try await waitUntil("ring after no text") { fresh.model.loadProgress == nil }
        try check(first != nil && fresh.model.result?.awaitingText == false, "The ring ends when the document reader finds no text")
        await fresh.finish()

        // Both readers fail.
        let failing = try await ReadingStage(root.appending(path: "failing"), images: 1, liveText: .failing)
        try await failing.open(0)
        failing.document.answer(failure: true)
        try await waitUntil("ring after both failed") { failing.model.loadProgress == nil }
        try check(failing.model.notice == "Couldn’t read the text in this image.", "The ring ends when both readers have failed")
        await failing.finish()

        // The document reader fails and Live Text's text is all there is.
        let backup = try await ReadingStage(root.appending(path: "backup"), images: 1)
        try await backup.open(0)
        backup.document.answer(failure: true)
        try await waitUntil("ring after the backup") { backup.model.loadProgress == nil }
        try check(backup.model.canCopyAll, "The ring ends when the document reader failed and Live Text finished")

        // A picture that can't be decoded: the panel stays on the previous image.
        backup.document.releaseAll()
        await backup.finish()
        let broken = try await ReadingStage(root.appending(path: "broken"), images: 2)
        try await broken.open(1)
        broken.document.answer(with: broken.reading(1), width: broken.width(1))
        try await waitUntil("first image ready") { broken.model.result?.fragmentMap != nil && broken.model.loadProgress == nil }
        try Data("not a picture".utf8).write(to: broken.folder(0).appending(path: "image.png"))
        broken.model.selectHistory(broken.ids[0])
        try await waitUntil("ring after a broken picture") { broken.model.loadProgress == nil && broken.model.notice != nil }
        try check(broken.model.activeHistoryID == broken.ids[1], "A picture that can't be opened ends the ring and keeps the previous image")
        await broken.finish()

        // While macOS prepares the document reader, the ring keeps running, also with Live Text's text shown.
        let preparing = try await ReadingStage(root.appending(path: "preparing"), images: 1, ready: false)
        try await preparing.open(0)
        try await waitUntil("Live Text while preparing") { preparing.model.canCopyAll }
        try await ReadingChecks.settle(0.6)
        try check(preparing.model.isPreparingImage, "While the reader is being prepared, the ring keeps running")
        preparing.preparation.answer(losesText: false)
        try await waitUntil("reading once ready") { preparing.document.waiting == 1 }
        preparing.document.answer(with: preparing.reading(0))
        try await waitUntil("ring after preparation") { preparing.model.loadProgress == nil }
        try check(preparing.model.result?.fragmentMap != nil, "It ends when the prepared reader's result arrives")
        await preparing.finish()

        // A reading that never finishes: after two minutes Live Text's text is final.
        let hanging = try await ReadingStage(root.appending(path: "hanging"), images: 1)
        try await hanging.open(0)
        try await hanging.clock.pass(3)
        try await waitUntil("backup") { hanging.model.canCopyAll }
        try check(hanging.model.isPreparingImage, "With Live Text's text shown, the ring keeps running while the document reader works")
        try await hanging.clock.pass(117)
        try await waitUntil("ring after the time limit") { hanging.model.loadProgress == nil }
        try check(true, "After two minutes without a result the ring ends")
        await hanging.finish()

        // Choosing another image while it runs: the old image's result doesn't close the new ring.
        let switching = try await ReadingStage(root.appending(path: "switching"), images: 2)
        try await switching.open(0)
        let ringA = switching.model.loadProgress?.id
        try await switching.open(1)
        let ringB = switching.model.loadProgress?.id
        switching.document.answer(with: switching.reading(0), width: switching.width(0))
        try await ReadingChecks.settle(0.5)
        try check(ringA != ringB && switching.model.loadProgress?.id == ringB && switching.model.isPreparingImage,
                  "Another image starts a new ring, and the old image's result doesn't close it")
        switching.document.answer(with: switching.reading(1), width: switching.width(1))
        try await waitUntil("new ring ends") { switching.model.loadProgress == nil }
        await switching.finish()
    }

    // MARK: Clicks, double-clicks and closing the panel

    private static func checkClicksAndPanel(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2, liveText: .failing)
        try await stage.open(0)
        let ring = stage.model.loadProgress?.id
        stage.model.selectHistory(stage.ids[1])
        stage.model.selectHistory(stage.ids[1])
        try await waitUntil("second image") { stage.model.activeHistoryID == stage.ids[1] }
        let second = stage.model.loadProgress
        stage.model.selectHistory(stage.ids[1])
        try await ReadingChecks.settle()
        try check(second?.id != ring && stage.model.loadProgress?.id == second?.id && stage.document.calls == 2,
                  "A double-click is one load, and clicking the image while its ring runs doesn't start another")
        stage.model.dismissed()
        try await ReadingChecks.settle()
        stage.model.opened()
        try check(stage.model.loadProgress?.id == second?.id && stage.model.loadProgress?.started == second?.started,
                  "Closing and opening the panel while it runs keeps the same ring")
        stage.document.answer(failure: true, width: stage.width(1))
        try await waitUntil("error") { stage.model.notice != nil && stage.model.loadProgress == nil }
        stage.model.selectHistory(stage.ids[1])
        try await waitUntil("new attempt") { stage.document.calls == 3 }
        try check(stage.model.isPreparingImage, "After a failed reading, clicking the image tries again with a new ring")
        await stage.finish()
    }

    // MARK: Going back to an image that is still being prepared

    static func checkBackToPreparing(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2)
        try await stage.open(0)
        let ring = stage.model.loadProgress
        stage.model.reportUnmappedAddition()
        try check(stage.model.notice == nil, "While the ring runs, a ⌘-click on the image shows no message about letters")
        // Another image is chosen, and the first one again before the other appears.
        stage.model.selectHistory(stage.ids[1])
        try check(stage.model.loadProgress?.id != ring?.id, "Choosing another image starts its own ring")
        stage.model.selectHistory(stage.ids[0])
        try check(stage.model.activeHistoryID == stage.ids[0] && stage.model.loadProgress?.id == ring?.id &&
                  stage.model.loadProgress?.started == ring?.started && stage.model.isPreparingImage,
                  "Going back to an image that is still being prepared, before the other one appears, brings back its own ring")
        // The other picture can't be opened: the panel stays on the first image, and its ring carries on.
        try Data("not a picture".utf8).write(to: stage.folder(1).appending(path: "image.png"))
        stage.model.selectHistory(stage.ids[1])
        try await waitUntil("error for the broken picture") { stage.model.notice != nil }
        try check(stage.model.activeHistoryID == stage.ids[0] && stage.model.loadProgress?.id == ring?.id && stage.model.isPreparingImage,
                  "When another picture can't be opened, the image still being prepared keeps its ring")
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("ring ends when ready") { stage.model.loadProgress == nil && stage.model.result?.fragmentMap != nil }
        await stage.finish()
    }

    // MARK: Work while the ring runs

    private static func checkWorkWhileRunning(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2)
        let drags = { (text: String) in
            SavedSelection(fragments: [SelectedFragment(FragmentSpan(range: 0..<5, text: text,
                                                                      boxes: [CGRect(x: 10, y: 10, width: 50, height: 20)], firstLine: 1))])
        }
        try stage.store.saveSelection(drags("ALPHA"), for: stage.ids[0])
        try stage.store.saveSelection(drags("OTHER"), for: stage.ids[1])
        try await stage.open(0)
        try check(stage.model.isPreparingImage && stage.model.selectionText == "ALPHA" && stage.model.canEditCopyPreview,
                  "While the ring runs, saved drags are back and their preview can be edited")
        stage.model.editCopyPreview("ALPHA, edited")
        try check((try stage.store.selection(for: stage.ids[0])).fragments.first?.text == "ALPHA, edited", "The edit is saved to its image")
        stage.model.clearAllFragments()
        try check(stage.model.selectionText.isEmpty && stage.model.canUndoClearFragments, "Clear All works while the ring runs")
        stage.model.undoClearFragments()
        try check(stage.model.selectionText == "ALPHA, edited", "So does Undo")
        try stage.model.copyShortcutWhileLoading(on: stage.board, expected: "ALPHA, edited")
        try await stage.open(1)
        stage.model.editCopyPreview("OTHER, edited")
        try check((try stage.store.selection(for: stage.ids[1])).fragments.first?.text == "OTHER, edited" &&
                  (try stage.store.selection(for: stage.ids[0])).fragments.first?.text == "ALPHA, edited",
                  "After choosing another image, edits go to the new image and the first keeps its own")
        try await stage.clock.pass(3)
        try await waitUntil("Live Text's text") { stage.model.canCopyAll }
        stage.model.copy(all: true)
        try check(stage.board.string(forType: .string) == ReadingStage.liveWords && stage.model.isPreparingImage,
                  "Copy All works while the ring runs, as soon as there is text")
        await stage.finish()
    }

    private static func checkTranscriptWhileLoading(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 3)
        let model = stage.model!
        let ranges = [NSRange(location: 0, length: 5)]
        try stage.store.saveSelection(SavedSelection(nativeText: "ALPHA", nativeRanges: ranges, mode: .transcript),
                                      for: stage.ids[0])
        try stage.store.saveSelection(SavedSelection(nativeText: "IMAGE", nativeRanges: ranges, mode: .transcript,
                                                     preservesImageText: true, nativePreview: "My edit"),
                                      for: stage.ids[1])
        try Data("invalid".utf8).write(to: stage.folder(2).appending(path: "image.png"))

        try await stage.open(0)
        model.clearAllFragments()
        model.undoClearFragments()
        let restored = try stage.store.selection(for: stage.ids[0])
        try check(restored.nativeText == "ALPHA" && restored.nativeRanges == ranges,
                  "Undo before recognition preserves the ranges for the next reading")
        model.clearAllFragments()
        let cleared = try stage.store.selection(for: stage.ids[0])
        try check(cleared.nativeRanges.isEmpty && cleared.nativeText.isEmpty, "Clear All removes pending ranges from the saved draft")
        try await waitUntil("first reading started") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("first transcript") { model.canCopyAll }
        try check(model.showsTranscript && model.nativeRanges.isEmpty && !model.hasSelection,
                  "A late reading keeps the cleared transcript free of highlights")
        model.undoClearFragments()
        try check(model.nativeRanges == ranges && model.selectionText == "ALPHA", "Undo after recognition restores the highlight")

        model.selectHistory(stage.ids[2])
        try check(model.showsTranscript && model.result?.analysis.transcript == stage.text(0),
                  "Choosing another image keeps the displayed transcript throughout decoding")
        try await waitUntil("broken image rejected") { model.notice != nil }
        try check(model.showsTranscript && model.nativeRanges == ranges && model.activeHistoryID == stage.ids[0],
                  "A failed decode keeps the displayed transcript and its selection")

        try await stage.open(1)
        try check(model.showsTranscript && model.result?.awaitingText == true, "A saved transcript opens while its reading is pending")
        model.changeMode(.verify)
        try check(model.selectionText == "My edit", "Showing the image early retains the saved image selection and its edited preview")
        try await waitUntil("second reading started") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(1))
        try await waitUntil("saved image highlight") { !model.fragments.isEmpty }
        try check(model.selectionText == "My edit", "The image highlight recovers with the same edited preview")
        await stage.finish()
    }

    // MARK: Buttons stay in place

    private static func checkButtonsStayPut(_ root: URL) async throws {
        for (name, width, update) in [("wide", 998.0, false), ("narrow", 560.0, false), ("update", 998.0, true)] {
            // Live Text finds nothing either, so the third image really has no text.
            let stage = try await ReadingStage(root.appending(path: name), images: 3, liveText: .empty)
            let updates = update ? StandInUpdates() : nil
            let window = PanelWindow(PanelView(model: stage.model, updates: updates), width: width)
            defer { window.close() }
            try await stage.open(0)
            try await waitUntil("the reader to be asked") { stage.document.isAsked(forWidth: stage.width(0)) }
            stage.document.answer(with: stage.reading(0), width: stage.width(0))
            try await waitUntil("ready") { stage.model.result?.fragmentMap != nil && stage.model.loadProgress == nil }
            let before = try await window.buttonFrames()
            try await stage.open(1)
            let during = try await window.buttonFrames()
            try check(stage.model.isPreparingImage, "The ring runs (\(name))")
            try await waitUntil("the reader to be asked again") { stage.document.isAsked(forWidth: stage.width(1)) }
            stage.document.answer(with: stage.reading(1), width: stage.width(1))
            try await waitUntil("ready again") { stage.model.loadProgress == nil }
            let after = try await window.buttonFrames()
            try await stage.open(2)
            try await waitUntil("the reader to be asked once more") { stage.document.isAsked(forWidth: stage.width(2)) }
            stage.document.answer(with: .empty(size: stage.size(2)), width: stage.width(2))
            try await waitUntil("no text") { stage.model.loadProgress == nil && stage.model.result?.awaitingText == false }
            let empty = try await window.buttonFrames()
            // Accessibility frames of centred labels can round a point either way, so allow one point.
            func same(_ a: [String: CGRect], _ b: [String: CGRect]) -> Bool {
                a.count == b.count && a.allSatisfy { id, frame in
                    guard let other = b[id] else { return false }
                    return abs(frame.minX - other.minX) <= 1 && abs(frame.maxX - other.maxX) <= 1 && abs(frame.minY - other.minY) <= 1
                }
            }
            try check(same(before, during) && same(during, after) && same(after, empty) && before.count == 5,
                      "No button moves before, during or after a load, also for an image without text (\(name))")
            try check(window.isEnabled("toggleTranscript") == false, "For an image without text, Show Transcript stays greyed out (\(name))")
            await stage.finish()
        }
    }

    // MARK: Light, dark and VoiceOver

    private static func checkLooks(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1)
        let window = PanelWindow(PanelView(model: stage.model), width: 998)
        defer { window.close() }
        try await stage.open(0)
        try await waitUntil("VoiceOver label") { window.hasElement(labelled: "Preparing image") }
        try check(true, "VoiceOver calls the ring “Preparing image”")
        // Rings that started now, 3.5 s and 12.5 s ago, drawn at once rather than waiting for them to spin, beside one that has
        // faded out. Reduce Motion is set either way, rather than by changing the Mac's settings. The rings 3.5 s and 12.5 s in
        // are drawn side by side, so at the same moment: 9 s is five whole pulses of a still ring, which then look the same,
        // while spinning rings end up a tenth of a turn apart.
        let now = Date().timeIntervalSinceReferenceDate
        var faded = LoadProgress(started: now - 10, estimate: 1)
        faded.finished = now - 9
        let late = [LoadProgress(started: now - 3.5, estimate: 1), LoadProgress(started: now - 12.5, estimate: 1)]
        var none: [NSBitmapImageRep] = [], filling: [NSBitmapImageRep] = []
        var spinning: [[NSBitmapImageRep]] = [], still: [[NSBitmapImageRep]] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            none.append(try await ringDrawings([faded], appearance: appearance)[0])
            filling.append(try await ringDrawings([LoadProgress(started: now, estimate: 1)], appearance: appearance)[0])
            spinning.append(try await ringDrawings(late, appearance: appearance))
            still.append(try await ringDrawings(late, appearance: appearance, reducesMotion: true))
        }
        let drawn = (0..<2).allSatisfy {
            differ(filling[$0], none[$0]) && differ(spinning[$0][0], none[$0]) && differ(spinning[$0][0], filling[$0])
        }
        try check(drawn && differ(none[0], none[1]) && differ(filling[0], filling[1]) && differ(spinning[0][0], spinning[1][0]) &&
                  stage.model.isPreparingImage, "The ring is drawn while it fills and while it spins, in light and dark")
        try check((0..<2).allSatisfy {
            differ(still[$0][0], none[$0]) && !differ(still[$0][0], still[$0][1]) && differ(spinning[$0][0], spinning[$0][1])
        }, "With Reduce Motion the ring is drawn without spinning: it looks the same 3.5 and 12.5 seconds in, where a spinning ring has turned")
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("ring gone") { stage.model.loadProgress == nil }
        try await ReadingChecks.settle(0.2)
        try check(!window.hasElement(labelled: "Preparing image"), "Once it ends, the ring is gone, so nothing keeps animating")
        await stage.finish()
    }

    /// Rings alone on the panel's background, drawn at once and side by side in one view, so all at the same moment.
    private static func ringDrawings(_ loads: [LoadProgress], appearance: NSAppearance.Name,
                                     reducesMotion: Bool = false) async throws -> [NSBitmapImageRep] {
        let rings = HStack(spacing: 0) { ForEach(loads, id: \.id) { ProgressRing(load: $0).padding(8) } }
        let host = NSHostingView(rootView: rings.environment(\.ringReducesMotion, reducesMotion).background(PanelPalette.window))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: appearance)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await ReadingChecks.settle(0.1)
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CheckFailure("Could not render the ring.") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let whole = bitmap.cgImage else { throw CheckFailure("Could not render the rings.") }
        let width = whole.width / loads.count
        return try (0..<loads.count).map { index in
            guard let ring = whole.cropping(to: CGRect(x: index * width, y: 0, width: width, height: whole.height)) else {
                throw CheckFailure("Could not cut out a ring.")
            }
            return NSBitmapImageRep(cgImage: ring)
        }
    }

    /// Whether two drawings of the same size differ clearly in more than a few pixels.
    private static func differ(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return true }
        var changed = 0
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide {
                guard let p = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let q = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let difference = max(abs(p.redComponent - q.redComponent), abs(p.greenComponent - q.greenComponent),
                                     abs(p.blueComponent - q.blueComponent), abs(p.alphaComponent - q.alphaComponent))
                if difference > 0.1 { changed += 1 }
            }
        }
        return changed >= 10
    }
}

extension RingChecks {
    // MARK: Leaving an image while it is still being read

    /// The image being left can still fail while the next one decodes. Its message doesn't stay on the next image.
    private static func checkFailureWhileSwitching(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2, liveText: .failing)
        let model = stage.model!
        _ = try stage.store.saveReading(stage.reading(1), for: stage.ids[1])
        // A big picture takes a while to decode, so the first image's failure arrives meanwhile.
        try bigPicture().write(to: stage.folder(1).appending(path: "image.png"))
        try await stage.open(0)
        try await stage.clock.pass(2.5)
        model.selectHistory(stage.ids[1])
        stage.document.answer(failure: true, width: stage.width(0))
        try await waitUntil("first image failed") { model.notice != nil || model.activeHistoryID == stage.ids[1] }
        try check(model.activeHistoryID == stage.ids[0] && model.notice == "Couldn’t read the text in this image.",
                  "The image being left can fail while the next one decodes")
        try await waitUntil("second image") { model.activeHistoryID == stage.ids[1] && model.result?.fragmentMap != nil }
        try check(model.footerNotice == nil && model.result?.analysis.transcript == stage.text(1),
                  "Its failure doesn't show on the image that opens")
        await stage.finish()
    }

    private static func bigPicture() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 7000, pixelsHigh: 5000, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not make a big picture.") }
        return png
    }

    /// A drag that began on the image being left can end after the next image is shown. It doesn't change that image.
    private static func checkDragAcrossSwitch(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2)
        for index in 0..<2 { _ = try stage.store.saveReading(stage.reading(index), for: stage.ids[index]) }
        let window = PanelWindow(PanelView(model: stage.model), width: 998)
        defer { window.close() }
        try await stage.open(0)
        guard let span = stage.model.result?.fragmentMap?.span(in: 0..<5) else { throw CheckFailure("No ALPHA on the first image.") }
        var canvas: FragmentSelectionView?
        try await waitUntil("canvas of the first image") {
            window.host.layoutSubtreeIfNeeded()
            canvas = descendant(of: window.host) { (view: FragmentSelectionView) in view.map != nil && view.sourceSize == stage.size(0) }
            return canvas != nil
        }
        guard let begin = canvas?.beginTextInteraction, let commit = canvas?.commitFragment else { throw CheckFailure("No canvas.") }
        try await stage.open(1)
        try await waitUntil("second image ready") { stage.model.result?.fragmentMap != nil }
        begin()
        commit(span, false)
        try check(stage.model.fragments.isEmpty && (try stage.store.selection(for: stage.ids[1])).fragments.isEmpty,
                  "A drag from the image being left doesn't change the selection of the image that opens")
        await stage.finish()
    }

    // MARK: Typing while saved text is found

    /// Saved text found behind the copy preview while someone types in it leaves the caret where it was.
    private static func checkTypingWhileRestoring(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2)
        let model = stage.model!
        try stage.store.saveSelection(SavedSelection(nativeText: "LIVE", nativeRanges: [NSRange(location: 0, length: 4)]), for: stage.ids[0])
        try stage.store.saveSelection(SavedSelection(nativeText: "IMAGE", nativeRanges: [NSRange(location: 0, length: 5)]), for: stage.ids[1])
        let window = PanelWindow(PanelView(model: model), width: 998)
        defer { window.close() }
        try await stage.open(0)
        let editor = try await focusPreview(in: window.host, showing: "LIVE")
        editor.insertText("!", replacementRange: NSRange(location: 4, length: 0))
        try await waitUntil("typed in the preview") { model.selectionText == "LIVE!" }
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        try await stage.clock.pass(3)
        try await waitUntil("Live Text's text") { model.canCopyAll && model.nativeRanges == [NSRange(location: 0, length: 4)] }
        try await ReadingChecks.settle(0.2)
        window.host.layoutSubtreeIfNeeded()
        try check(editor.string == "LIVE!" && editor.selectedRange() == NSRange(location: 3, length: 0),
                  "Saved ranges found in Live Text's text leave the copy preview's caret where it was")
        try previewUndo(in: window.panel)
        try check(model.selectionText == "LIVE", "Typing from before they were found can still be undone")
        stage.document.answer(with: stage.reading(0), width: stage.width(0))
        try await ReadingChecks.settle()

        try await stage.open(1)
        let second = try await focusPreview(in: window.host, showing: "IMAGE")
        second.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        try await waitUntil("typed in the preview again") { model.selectionText == "IMAGE!" }
        second.setSelectedRange(NSRange(location: 2, length: 0))
        try await waitUntil("second reading started") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(1), width: stage.width(1))
        try await waitUntil("saved text found on the image") { !model.fragments.isEmpty }
        try await ReadingChecks.settle(0.2)
        window.host.layoutSubtreeIfNeeded()
        try check(second.string == "IMAGE!" && second.selectedRange() == NSRange(location: 2, length: 0) && model.selectionText == "IMAGE!",
                  "Saved text found on the image leaves the copy preview's caret where it was")
        await stage.finish()
    }

    // MARK: Installing an update

    private static func checkUpdateClosesConfirmation(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2)
        let model = stage.model!
        try await stage.open(0)
        await model.requestClearHistory()
        try check(model.storageConfirmation != nil, "Clear History asks first")
        try await model.finishEditingForUpdate()
        await model.confirmStorageChange()
        try check(model.storageConfirmation == nil && model.historyEntries.count == 2,
                  "Installing an update closes an open storage confirmation and changes nothing")
        model.resumeAfterFailedUpdate()
        await stage.finish()
    }
}

extension PanelModel {
    /// ⌘C in the copy preview while the ring runs.
    func copyShortcutWhileLoading(on board: NSPasteboard, expected: String) throws {
        copyPreviewText(selectionText)
        try check(board.string(forType: .string) == expected, "⌘C copies the selection while the ring runs")
    }
}

/// An update offer that is always there, so the toolbar shows its button.
@MainActor
final class StandInUpdates: UpdateChecking {
    var canCheck: Bool { true }
    var availableUpdate: UpdateOffer? { UpdateOffer(build: "99", displayVersion: "9.9") }
    var didJustUpdate: Bool { false }
    var automaticChecks: Bool { false }
    func setAutomaticChecks(_ enabled: Bool) {}
    func check() {}
    func acknowledgeUpdate() {}
}

/// The panel in a window far off screen.
@MainActor
final class PanelWindow {
    let host: NSView
    let panel: NSPanel
    static let buttons = ["zoomOut", "actualSize", "zoomIn", "fitImage", "toggleTranscript"]

    init(_ view: some View, width: CGFloat) {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        self.host = host
        panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: CGSize(width: width, height: 660)),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
    }

    func close() { panel.orderOut(nil) }

    func buttonFrames() async throws -> [String: CGRect] {
        try await ReadingChecks.settle(0.1)
        host.layoutSubtreeIfNeeded()
        var frames: [String: CGRect] = [:]
        for id in Self.buttons {
            if let frame = accessibilityButton(id, in: host)?.accessibilityFrame?() { frames[id] = frame.integral }
        }
        return frames
    }

    func isEnabled(_ id: String) -> Bool? { accessibilityButton(id, in: host)?.isAccessibilityEnabled?() }

    func hasElement(labelled label: String) -> Bool {
        host.layoutSubtreeIfNeeded()
        func search(_ element: AnyObject) -> Bool {
            if element.accessibilityLabel?() == label { return true }
            return (element.accessibilityChildren?() ?? []).contains { search($0 as AnyObject) }
        }
        return search(host)
    }
}
