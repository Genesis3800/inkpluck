import AppKit
import Darwin
import Synchronization

/// Reading history images: saved readings, the Live Text backup, timeouts, preparing the document reader, and text that is
/// in use when a late result arrives. The readers and the clock are stand-ins, so nothing waits for real.
@MainActor
enum ReadingChecks {
    static func run(directory: URL) async throws {
        try await checkDocumentTimes(directory.appending(path: "times"))
        try await checkRetryOrder(directory.appending(path: "retry-first"), retryFirst: true)
        try await checkRetryOrder(directory.appending(path: "retry-last"), retryFirst: false)
        try await checkFailures(directory.appending(path: "failures"))
        try await checkEmptyResults(directory.appending(path: "empty"))
        try await checkPreparation(directory.appending(path: "preparation"))
        try await checkWarmUp(directory.appending(path: "warm-up"))
        try await checkOpenImageAfterPreparationFailure(directory.appending(path: "failed-preparation"))
        try await checkTextInUse(directory.appending(path: "hands"))
        try await checkSharedReadings(directory.appending(path: "shared"))
        try await checkFinishedReadingsLeaveMemory(directory.appending(path: "memory"))
        try await checkSearchWithoutPicture(directory.appending(path: "search-picture"))
        try await checkSaveOrder(directory.appending(path: "save-order"))
        try await checkTimers(directory.appending(path: "timers"))
        try await checkRemovalAndQuit(directory.appending(path: "removal"))
        try await checkSavedReadings(directory.appending(path: "saved"))
        try await checkTablesWithoutRows(directory.appending(path: "no-rows"))
        try await checkDamagedSelections(directory.appending(path: "damaged-selections"))
        try await checkOldSelections(directory.appending(path: "old"))
        try await checkDraftAfterTemporaryReading(directory.appending(path: "draft-recovery"))
        try await checkSearchReplacement(directory.appending(path: "search"))
        try await checkSearchKeepsOpenedImage(directory.appending(path: "search-opened"))
        try await checkCapturedImageCatchUp(directory.appending(path: "capture-while-preparing"))
        try await checkSearchTextAtQuit(directory.appending(path: "search-quit"))
        try await checkSearchRowRetry(directory.appending(path: "search-retry"))
        try await checkUnreadAfterPreparation(directory.appending(path: "unread"))
        try await checkCommandDrags(directory.appending(path: "command-drags"))
        try await checkTurns()
    }

    // MARK: One document reading at a time

    private static func checkTurns() async throws {
        let turns = ReadingTurns(limit: .seconds(30))
        let events = EventList()
        let first = Task(priority: .utility) {
            try await turns.run {
                events.add("first starts")
                try await Task.sleep(for: .milliseconds(300))
                events.add("first ends")
            }
        }
        try await waitUntil("first reading holds the turn") { events.all == ["first starts"] }
        let background = Task(priority: .utility) { try await turns.run { events.add("background") } }
        try await Task.sleep(for: .milliseconds(60))
        let opened = Task(priority: .userInitiated) { try await turns.run { events.add("opened") } }
        try await first.value
        try await background.value
        try await opened.value
        try check(events.all == ["first starts", "first ends", "opened", "background"],
                  "Readings take turns, and one someone is waiting for goes before a background reading that hasn't started")

        let short = ReadingTurns(limit: .milliseconds(250))
        let stuck = Task(priority: .utility) {
            try await short.run {
                events.add("stuck starts")
                try await Task.sleep(for: .seconds(30))
            }
        }
        try await waitUntil("stuck reading holds the turn") { events.all.contains("stuck starts") }
        let start = ContinuousClock.now
        try await short.run { events.add("after a stuck reading") }
        let waited = ContinuousClock.now - start
        stuck.cancel()
        try check(waited >= .milliseconds(150) && waited < .seconds(5),
                  "A reading that never ends stops holding up the others after its time limit")

        // The editor waits for the opened image's background reading at its own priority, as ImageReadings.hurry does.
        let raised = ReadingTurns(limit: .seconds(30))
        let order = EventList()
        let holder = Task(priority: .utility) {
            try await raised.run {
                try await Task.sleep(for: .milliseconds(300))
                order.add("holder")
            }
        }
        try await Task.sleep(for: .milliseconds(60))
        let older = Task(priority: .utility) { try await raised.run { order.add("older") } }
        try await Task.sleep(for: .milliseconds(60))
        let openedImage = Task(priority: .utility) { try await raised.run { order.add("opened") } }
        try await Task.sleep(for: .milliseconds(60))
        let editor = Task(priority: .userInitiated) { try? await openedImage.value }
        try await holder.value
        try await older.value
        await editor.value
        try check(order.all == ["holder", "opened", "older"],
                  "A background reading whose image is opened while it waits goes before the other background readings")
    }

    // MARK: ⌘-drags over earlier drags

    private static func checkCommandDrags(_ root: URL) async throws {
        // A drag saved from an earlier reading: its place is a pixel off, so it is found by position.
        let stage = try await ReadingStage(root, images: 2)
        let earlier = FragmentSpan(range: 0..<6, text: "ALPHA ", boxes: [CGRect(x: 11, y: 10, width: 50, height: 20)], firstLine: 1)
        try stage.store.saveSelection(SavedSelection(fragments: [SelectedFragment(earlier)]), for: stage.ids[0])
        try await stage.open(0)
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("letters") { stage.model.result?.fragmentMap != nil }
        guard let map = stage.model.result?.fragmentMap, let whole = map.span(in: 0..<10), let first = map.span(in: 0..<6) else {
            throw CheckFailure("No letters to drag.")
        }
        stage.model.commitFragment(whole, additive: true)
        try check(stage.model.selectionText == "ALPHA BETA",
                  "A ⌘-drag over a saved drag that ends with a space adds the rest without a second space")
        // A drag made from this reading keeps its exact range.
        stage.model.commitFragment(first, additive: false)
        stage.model.commitFragment(whole, additive: true)
        try check(stage.model.selectionText == "ALPHA BETA" && stage.model.fragments.count == 2,
                  "A ⌘-drag over a new drag that ends with a space adds only the letters after it")
        await stage.finish()
    }

    // MARK: The document reader finishes at 1 s, 2.5 s, 10 s and never

    private static func checkDocumentTimes(_ root: URL) async throws {
        for seconds in [1.0, 2.5] {
            let stage = try await ReadingStage(root.appending(path: "\(seconds)"), images: 1)
            try await stage.open(0)
            try await stage.clock.pass(seconds)
            try check(!stage.model.canCopyAll, "Nothing is shown before the document reader finishes at \(seconds) s")
            stage.document.answer(with: stage.reading(0))
            try await waitUntil("document at \(seconds) s") { stage.model.result?.fragmentMap != nil && stage.hasSavedReading(0) }
            try check(stage.model.result?.analysis.transcript == stage.text(0) && stage.model.result?.usesBackup == false &&
                      stage.liveText.calls == (seconds > 2 ? 1 : 0),
                      seconds > 2 ? "At 2.5 s the document reader beats Live Text, which started at 2 s and is dropped"
                                  : "At 1 s the document reader's text arrives and Live Text never starts")
            try check(stage.hasSavedReading(0), "The document reader's result is saved in the image's folder")
            await stage.finish()
        }

        let slow = try await ReadingStage(root.appending(path: "10"), images: 1)
        try await slow.open(0)
        try await slow.clock.pass(2)
        try await waitUntil("Live Text at 2 s") { slow.liveText.calls == 1 }
        try check(!slow.model.canCopyAll, "Live Text's text waits until 3 s")
        try await slow.clock.pass(1)
        try await waitUntil("Live Text's text at 3 s") { slow.model.canCopyAll }
        try check(slow.model.result?.analysis.transcript == ReadingStage.liveWords && slow.model.result?.fragmentMap == nil &&
                  slow.model.links.isEmpty && !slow.hasSavedReading(0),
                  "From 3 s Live Text's text stands in, without dragging or buttons, and isn't saved")
        try await slow.clock.pass(7)
        slow.document.answer(with: slow.reading(0))
        try await waitUntil("document at 10 s") { slow.model.result?.fragmentMap != nil && slow.hasSavedReading(0) }
        try check(slow.model.result?.analysis.transcript == slow.text(0) && slow.hasSavedReading(0),
                  "At 10 s the document reader's text replaces Live Text's and is saved")
        await slow.finish()

        let never = try await ReadingStage(root.appending(path: "never"), images: 2)
        try await never.open(0)
        try await never.clock.pass(3)
        try await waitUntil("backup while the reader hangs") { never.model.canCopyAll }
        try await never.clock.pass(117)
        try await settle()
        try check(never.document.waiting == 1 && never.model.result?.usesBackup == true,
                  "After two minutes without a result the reading counts as failed, and Live Text's text stays")
        try await never.open(1)
        never.document.answer(with: never.reading(1), width: never.width(1))
        try await waitUntil("other image") { never.model.result?.fragmentMap != nil }
        try await never.open(0)
        try await waitUntil("a new reading of the failed image") { never.document.waiting == 2 && never.document.calls == 3 }
        try check(true, "Opening the failed image again starts a new reading")
        // The first reading still finishes. Its result is used and saved.
        never.document.answer(with: never.reading(0), index: 0)
        try await waitUntil("late result") { never.model.result?.fragmentMap != nil && never.hasSavedReading(0) }
        try check(never.model.result?.analysis.transcript == never.text(0), "A reading that finishes after its time limit is still used")
        never.document.answer(failure: true)
        try await settle()
        try check(try never.store.searchTranscriptIDs(TranscriptIndex.normalize(never.text(0))).contains(never.ids[0]) &&
                  never.model.result?.analysis.transcript == never.text(0),
                  "A failed retry keeps an earlier late success in the editor and search")
        await never.finish()
    }

    private static func checkRetryOrder(_ root: URL, retryFirst: Bool) async throws {
        let stage = try await ReadingStage(root, images: 2)
        try await stage.open(0)
        try await stage.clock.pass(3)
        try await waitUntil("backup for timed-out image") { stage.model.canCopyAll }
        try await stage.clock.pass(117)
        try await settle()
        try await stage.open(1)
        stage.document.answer(with: stage.reading(1), width: stage.width(1))
        try await waitUntil("second image ready") { stage.model.result?.fragmentMap != nil }
        try await stage.open(0)
        try await waitUntil("overlapping retry") { stage.document.waiting == 2 }

        let id = stage.ids[0]
        let old = stage.reading(0)
        var fresh = old
        fresh.text = "FRESH TEXT"
        fresh.lines[0].text = fresh.text
        @MainActor func cached() throws -> TextReading? {
            guard case .reading(let value)? = try stage.store.savedReading(for: id) else { return nil }
            return value
        }
        if retryFirst {
            stage.document.answer(with: fresh, index: 1)
            try await waitUntil("successful retry on disk") { (try? cached()) == fresh }
            stage.document.answer(with: old)
            try await settle()
            try check(try cached() == fresh && stage.model.result?.analysis.transcript == fresh.text,
                      "A timed-out reading finishing last keeps the successful retry in the editor and on disk")
        } else {
            stage.document.answer(with: old)
            try await waitUntil("late first success on disk") { (try? cached()) == old }
            guard let span = stage.model.result?.fragmentMap?.span(in: 0..<5) else { throw CheckFailure("No provisional text to select.") }
            stage.model.commitFragment(span, additive: false)
            stage.model.editCopyPreview("Keep my edit")
            stage.document.answer(with: fresh)
            try await waitUntil("retry replaces earlier success") { (try? cached()) == fresh }
            try check(stage.model.selectionText == "Keep my edit",
                      "A retry finishing after earlier usable text preserves the open selection's edit")
        }
        try check(try stage.store.searchTranscriptIDs(TranscriptIndex.normalize(fresh.text)).contains(id) &&
                  !stage.store.searchTranscriptIDs(TranscriptIndex.normalize(old.text)).contains(id),
                  "Search indexes only the successful retry after the earlier reading finishes")
        try await stage.open(1, waitForText: true)
        try await stage.open(0, waitForText: true)
        try check(stage.model.result?.analysis.transcript == fresh.text && stage.document.calls == 3,
                  "Reopening the screenshot uses the successful retry without reading it again")
        await stage.finish()
    }

    // MARK: Failures

    private static func checkFailures(_ root: URL) async throws {
        let failing = try await ReadingStage(root.appending(path: "document"), images: 1)
        try await failing.open(0)
        failing.document.answer(failure: true)
        try await waitUntil("Live Text at once after a failure") { failing.model.canCopyAll }
        try check(failing.clock.now < 1 && failing.model.result?.analysis.transcript == ReadingStage.liveWords &&
                  failing.model.notice == nil && !failing.hasSavedReading(0),
                  "When the document reader fails, Live Text's text appears at once, with no message")
        await failing.finish()

        let both = try await ReadingStage(root.appending(path: "both"), images: 1, liveText: .failing)
        try await both.open(0)
        try await both.clock.pass(2.5)
        try await settle()
        try check(both.model.notice == nil, "If Live Text fails while the document reader is still reading, the panel keeps waiting")
        both.document.answer(failure: true)
        try await waitUntil("error") { both.model.notice != nil }
        try check(both.model.notice == "Couldn’t read the text in this image." && !both.model.canCopyAll,
                  "Only when both readers have failed does the panel show today's error")
        await both.finish()

        let unsupported = try await ReadingStage(root.appending(path: "unsupported"), images: 1, liveText: .unsupported)
        try await unsupported.open(0)
        try await unsupported.clock.pass(5)
        try await settle()
        try check(!unsupported.model.canCopyAll && unsupported.model.notice == nil,
                  "Without Live Text the panel keeps waiting for a slow document reader")
        unsupported.document.answer(with: unsupported.reading(0))
        try await waitUntil("document without Live Text") { unsupported.model.result?.fragmentMap != nil }
        try check(unsupported.model.result?.analysis.transcript == unsupported.text(0), "A Mac without Live Text still reads images")
        try await unsupported.open(0, waitForText: false)
        await unsupported.finish()

        let stuck = try await ReadingStage(root.appending(path: "stuck"), images: 1, liveText: .hanging)
        try await stuck.open(0)
        stuck.document.answer(failure: true)
        // The document reader's own two-minute timer and Live Text's.
        try await waitUntil("Live Text's time limit") { stuck.liveText.calls == 1 && stuck.clock.sleepers(until: 120) == 2 }
        try await stuck.clock.pass(119)
        try check(stuck.model.notice == nil, "While Live Text is still working after a failed document reading, the panel waits")
        try await stuck.clock.pass(1)
        try await waitUntil("error after Live Text's limit") { stuck.model.notice == "Couldn’t read the text in this image." }
        try check(stuck.model.result?.awaitingText == false, "If Live Text never finishes either, the error shows after two minutes")
        await stuck.finish()

        let unsupportedFailure = try await ReadingStage(root.appending(path: "unsupported-failure"), images: 1, liveText: .unsupported)
        try await unsupportedFailure.open(0)
        unsupportedFailure.document.answer(failure: true)
        try await waitUntil("error without Live Text") { unsupportedFailure.model.notice == "Couldn’t read the text in this image." }
        try check(true, "Without Live Text, a failed document reading shows today's error")
        await unsupportedFailure.finish()
    }

    // MARK: Empty results

    private static func checkEmptyResults(_ root: URL) async throws {
        let hidden = try await ReadingStage(root.appending(path: "hidden"), images: 1)
        try await hidden.open(0)
        hidden.document.answer(with: .empty(size: hidden.size(0)))
        try await waitUntil("Live Text's text for an image the document reader found empty") { hidden.model.canCopyAll }
        try check(hidden.model.result?.analysis.transcript == ReadingStage.liveWords && !hidden.hasSavedReading(0),
                  "An empty reading where Live Text finds text counts as failed and isn't saved")
        await hidden.finish()

        let blank = try await ReadingStage(root.appending(path: "blank"), images: 1, liveText: .empty)
        try await blank.open(0)
        blank.document.answer(with: .empty(size: blank.size(0)))
        try await waitUntil("no text") { blank.model.result?.awaitingText == false && blank.hasSavedReading(0) }
        try check(!blank.model.canCopyAll && blank.model.notice == nil && blank.hasSavedReading(0),
                  "When neither reader finds text, the image has no text and that is saved")
        await blank.finish()
        let unsure = try await ReadingStage(root.appending(path: "unsure"), images: 1, liveText: .failing)
        try await unsure.open(0)
        unsure.document.answer(with: .empty(size: unsure.size(0)))
        try await waitUntil("no text when Live Text can't tell") { unsure.model.result?.awaitingText == false && unsure.hasSavedReading(0) }
        try check(!unsure.model.canCopyAll && unsure.model.notice == nil && unsure.hasSavedReading(0),
                  "When the document reader finds no text and Live Text fails, the image has no text and that is saved")
        await unsure.finish()

        let reopened = try await ReadingStage(root.appending(path: "blank"), images: 0)
        try await reopened.open(0, waitForText: false)
        try await waitUntil("saved empty reading") { reopened.model.result?.awaitingText == false }
        try check(reopened.document.calls == 0, "An image saved without text opens without reading it again")
        await reopened.finish()
    }

    // MARK: Preparing the document reader

    private static func checkPreparation(_ root: URL) async throws {
        let waiting = try await ReadingStage(root.appending(path: "not-ready"), images: 1, ready: false)
        try await waiting.open(0, waitForText: false)
        try await waitUntil("Live Text at once while the reader isn't ready") { waiting.model.canCopyAll }
        try check(waiting.clock.now < 1 && waiting.document.calls == 0 && waiting.preparation.tests == 1,
                  "While macOS prepares the document reader, Live Text stands in at once")
        waiting.preparation.answer(losesText: false)
        try await waitUntil("reading once ready") { waiting.document.waiting == 1 }
        waiting.document.answer(with: waiting.reading(0))
        try await waitUntil("document once ready") { waiting.model.result?.fragmentMap != nil }
        try check(waiting.model.result?.analysis.transcript == waiting.text(0) && waiting.preparation.remembered == ReadingStage.build,
                  "When the reader becomes ready, the open image is read with it first, and the macOS build is remembered")
        await waiting.finish()

        let old = try await ReadingStage(root.appending(path: "old-build"), images: 1, ready: false, remembered: "25A1")
        try await waitUntil("preparing for a new macOS build") { old.preparation.tests == 1 }
        try check(true, "A remembered build from an earlier macOS means the reader is prepared and tested again")
        old.preparation.answer(losesText: false)
        try await waitUntil("remembered the new build") { old.preparation.remembered == ReadingStage.build }
        await old.finish()

        let broken = try await ReadingStage(root.appending(path: "fails"), images: 2, ready: false)
        try await waitUntil("first preparation") { broken.preparation.tests == 1 }
        broken.preparation.answer(failure: true)
        try await settle()
        try await broken.open(0, waitForText: false)
        try await waitUntil("prepared again when an image is opened") { broken.preparation.tests == 2 }
        try check(broken.preparation.remembered == nil, "A preparation that failed is tried again when an image is opened")
        await broken.finish()

        let once = try await ReadingStage(root.appending(path: "bad-once"), images: 1, ready: false)
        try await waitUntil("test") { once.preparation.tests == 1 }
        once.preparation.answer(losesText: true)
        try await waitUntil("test again") { once.preparation.tests == 2 }
        once.preparation.answer(losesText: false)
        try await waitUntil("ready after a repair") { once.preparation.remembered == ReadingStage.build }
        try check(once.preparation.discards == 1, "A preparation that loses text is discarded and prepared again")
        await once.finish()

        let thrice = try await ReadingStage(root.appending(path: "bad-thrice"), images: 1, ready: false)
        for test in 1...3 {
            try await waitUntil("test \(test)") { thrice.preparation.tests == test }
            thrice.preparation.answer(losesText: true)
        }
        try await thrice.open(0, waitForText: false)
        try await waitUntil("reading with the last preparation") { thrice.document.waiting == 1 }
        try check(thrice.preparation.discards == 2 && thrice.preparation.remembered == nil,
                  "After three bad preparations in a row the last one is used until the next launch")
        await thrice.finish()

        let hanging = try await ReadingStage(root.appending(path: "hangs"), images: 2, ready: false)
        try await waitUntil("hanging preparation") { hanging.preparation.tests == 1 }
        try await hanging.clock.pass(300)
        try await settle()
        try await hanging.open(0, waitForText: false)
        try await waitUntil("tried again after five minutes") { hanging.preparation.tests == 2 }
        try check(true, "A preparation without a result after five minutes is tried again when an image is opened")
        await hanging.finish()

        let slowStart = try await ReadingStage(root.appending(path: "slow-first-use"), images: 1)
        try await slowStart.open(0)
        try await slowStart.clock.pass(6)
        slowStart.document.answer(with: slowStart.reading(0))
        try await waitUntil("test after a slow first use") { slowStart.preparation.tests == 1 }
        try check(true, "A first reading slower than five seconds means macOS prepared the reader anew, so it is tested")
        slowStart.preparation.answer(losesText: true)
        try await waitUntil("tested again after a repair") { slowStart.preparation.tests == 2 }
        slowStart.preparation.answer(losesText: false)
        try await waitUntil("read again after the repair") { slowStart.document.waiting == 1 }
        try check(slowStart.document.calls == 2 && slowStart.preparation.discards == 1,
                  "An image read while a preparation that turned out bad was in use is read again once it is repaired")
        let replaced = slowStart.reading(0)
        slowStart.document.answer(with: replaced)
        try await waitUntil("saved again") {
            guard case .reading(let saved)? = try? slowStart.store.savedReading(for: slowStart.ids[0]) else { return false }
            return saved.text == replaced.text && slowStart.document.waiting == 0
        }
        await slowStart.finish()
    }

    private static func checkWarmUp(_ root: URL) async throws {
        let first = try await ReadingStage(root.appending(path: "first"), images: 1, ready: false, warmingUp: true)
        try await waitUntil("check") { first.preparation.tests == 1 }
        first.preparation.answer(losesText: false)
        try await waitUntil("warm-up") { first.preparation.warmUps == 1 }
        try await first.open(0, waitForText: true)
        try check(first.preparation.remembered == nil && first.document.calls == 0 && first.model.result?.usesBackup == true,
                  "After a passing check the reader reads one warm-up page, while Live Text still stands in")
        first.preparation.finishWarmUp()
        try await waitUntil("reading once warmed up") { first.document.waiting == 1 }
        try check(first.preparation.remembered == ReadingStage.build, "Once the warm-up is done, the reader is ready and the open image is read")
        await first.finish()

        let failing = try await ReadingStage(root.appending(path: "failing"), images: 1, ready: false, warmingUp: true)
        try await waitUntil("check") { failing.preparation.tests == 1 }
        failing.preparation.answer(losesText: false)
        try await waitUntil("warm-up") { failing.preparation.warmUps == 1 }
        failing.preparation.finishWarmUp(failing: true)
        try await waitUntil("ready after a failed warm-up") { failing.preparation.remembered == ReadingStage.build }
        try await failing.open(0)
        try await waitUntil("reading after a failed warm-up") { failing.document.waiting == 1 }
        try check(true, "A warm-up that fails still leaves the reader ready")
        await failing.finish()

        let hanging = try await ReadingStage(root.appending(path: "hanging"), images: 1, ready: false, warmingUp: true)
        try await waitUntil("check") { hanging.preparation.tests == 1 }
        hanging.preparation.answer(losesText: false)
        try await waitUntil("warm-up and its limit") {
            hanging.preparation.warmUps == 1 && hanging.clock.sleepers(until: ReaderReadiness.warmUpLimit) == 1
        }
        try await hanging.clock.pass(ReaderReadiness.warmUpLimit)
        try await waitUntil("ready after the warm-up's limit") { hanging.preparation.remembered == ReadingStage.build }
        try check(true, "A warm-up without a result after its own two-minute limit still leaves the reader ready")
        await hanging.finish()

        let repaired = try await ReadingStage(root.appending(path: "repaired"), images: 1, ready: false, warmingUp: true)
        try await waitUntil("first check") { repaired.preparation.tests == 1 }
        repaired.preparation.answer(losesText: true)
        try await waitUntil("second check") { repaired.preparation.tests == 2 }
        try check(repaired.preparation.warmUps == 0, "A check that loses text is not followed by a warm-up")
        repaired.preparation.answer(losesText: false)
        try await waitUntil("warm-up after the repair") { repaired.preparation.warmUps == 1 }
        try check(true, "The check that passes after a repair is followed by a warm-up")
        await repaired.finish()
    }

    private static func checkOpenImageAfterPreparationFailure(_ root: URL) async throws {
        let backup = try await ReadingStage(root.appending(path: "with-backup"), images: 1, ready: false)
        try await backup.open(0, waitForText: true)
        try await waitUntil("cold preparation started") { backup.preparation.tests == 1 }
        backup.preparation.answer(failure: true)
        try await waitUntil("ring ends after preparation fails") { !backup.model.isPreparingImage }
        try check(backup.model.canCopyAll && backup.model.result?.analysis.transcript == ReadingStage.liveWords &&
                  backup.model.notice == nil, "When preparation fails, the open image keeps its Live Text result")
        await backup.finish()

        let failed = try await ReadingStage(root.appending(path: "without-backup"), images: 1, liveText: .failing, ready: false)
        try await failed.open(0)
        try await waitUntil("both readers started") { failed.liveText.calls == 1 && failed.preparation.tests == 1 }
        failed.preparation.answer(failure: true)
        try await waitUntil("both failures reach the panel") { failed.model.result?.readFailed == true && !failed.model.isPreparingImage }
        failed.model.selectHistory(failed.ids[0])
        try await waitUntil("clicking the same image retries preparation") { failed.preparation.tests == 2 }
        failed.preparation.answer(losesText: false)
        try await waitUntil("retried document reader") { failed.document.waiting == 1 }
        failed.document.answer(with: failed.reading(0))
        try await waitUntil("retried image is ready") { failed.model.result?.fragmentMap != nil }
        try check(failed.model.canCopyAll && failed.model.notice == nil, "Retrying the open image recovers from a failed preparation and backup")
        await failed.finish()
    }

    // MARK: Text in use when the document reader's result arrives

    private static func checkTextInUse(_ root: URL) async throws {
        for use in ["copied", "transcript", "closed"] {
            let stage = try await ReadingStage(root.appending(path: use), images: 1)
            try await stage.open(0)
            try await stage.clock.pass(3)
            try await waitUntil("backup") { stage.model.canCopyAll }
            switch use {
            case "copied": stage.model.copy(all: true)
            default:
                stage.model.changeMode(.transcript)
                let words = ReadingStage.liveWords as NSString
                stage.model.selectNative("LIVE", ranges: [words.range(of: "LIVE")])
            }
            stage.document.answer(with: stage.reading(0))
            try await waitUntil("dragging after a late result") { stage.model.result?.fragmentMap != nil && stage.hasSavedReading(0) }
            let kept = stage.model.result?.analysis.transcript == ReadingStage.liveWords
            switch use {
            case "copied":
                try check(kept && stage.hasSavedReading(0), "Text that was copied stays until the image is left, while dragging turns on")
                try await stage.open(0, waitForText: false)
            case "transcript":
                try check(kept, "Text stays while its transcript is open")
            default:
                try check(kept, "Text selected in the transcript stays while the panel is open")
                stage.model.dismissed()
                try check(stage.model.result?.analysis.transcript == stage.text(0) && stage.model.selectionText == "LIVE",
                          "Closing the panel ends the wait: the document reader's text takes over and the selection keeps its text")
            }
            await stage.finish()
        }
        let closedFirst = try await ReadingStage(root.appending(path: "closed-first"), images: 1)
        try await closedFirst.open(0)
        try await closedFirst.clock.pass(3)
        try await waitUntil("backup") { closedFirst.model.canCopyAll }
        closedFirst.model.changeMode(.transcript)
        closedFirst.model.selectNative("LIVE", ranges: [(ReadingStage.liveWords as NSString).range(of: "LIVE")])
        closedFirst.model.dismissed()
        closedFirst.document.answer(with: closedFirst.reading(0))
        try await waitUntil("result while the panel is closed") { closedFirst.model.result?.fragmentMap != nil }
        try check(closedFirst.model.result?.analysis.transcript == closedFirst.text(0) && closedFirst.model.selectionText == "LIVE",
                  "A result that arrives after the panel was closed replaces Live Text's text, and the selection keeps its text")
        await closedFirst.finish()

        let untouched = try await ReadingStage(root.appending(path: "untouched"), images: 1)
        try await untouched.open(0)
        try await untouched.clock.pass(3)
        try await waitUntil("backup") { untouched.model.canCopyAll }
        untouched.document.answer(with: untouched.reading(0))
        try await waitUntil("document") { untouched.model.result?.fragmentMap != nil }
        try check(untouched.model.result?.analysis.transcript == untouched.text(0),
                  "Untouched Live Text's text is replaced as soon as the document reader finishes")
        await untouched.finish()
    }

    // MARK: Shared readings and switching

    private static func checkSharedReadings(_ root: URL) async throws {
        let background = try await ReadingStage(root.appending(path: "background"), images: 1, indexed: false)
        try await waitUntil("history ready") { background.model.historySettingsReady }
        try await waitUntil("background reading") { background.document.waiting == 1 }
        try await background.open(0, waitForText: false)
        try await settle()
        try check(background.document.calls == 1, "Opening an image that is being read in the background waits for that reading")
        background.document.answer(with: background.reading(0))
        try await waitUntil("shared result") { background.model.result?.fragmentMap != nil }
        await background.finish()

        let switching = try await ReadingStage(root.appending(path: "switch"), images: 2)
        try await switching.open(0, waitForText: false)
        try await switching.open(1, waitForText: false)
        try await switching.open(0, waitForText: false)
        try await waitUntil("two readings") { switching.document.waiting == 2 }
        switching.document.answer(with: switching.reading(1), width: switching.width(1))
        try await settle()
        try check(switching.model.activeHistoryID == switching.ids[0] && switching.model.result?.awaitingText == true &&
                  switching.document.calls == 2, "Switching A, B, A keeps one reading each, and B's result doesn't land on A")
        switching.document.answer(with: switching.reading(0), width: switching.width(0))
        try await waitUntil("A's result") { switching.model.result?.fragmentMap != nil }
        try check(switching.model.result?.analysis.transcript == switching.text(0), "A's own result lands on A")
        try await switching.open(1, waitForText: false)
        try await waitUntil("B from its saved reading") { switching.model.result?.fragmentMap != nil }
        try check(switching.model.result?.analysis.transcript == switching.text(1) && switching.document.calls == 2,
                  "B's result was saved while A was open")
        await switching.finish()

        let closing = try await ReadingStage(root.appending(path: "close"), images: 1)
        try await closing.open(0)
        closing.model.dismissed()
        try await settle()
        closing.model.opened()
        closing.document.answer(with: closing.reading(0))
        try await waitUntil("result after reopening the panel") { closing.model.result?.fragmentMap != nil }
        try check(closing.document.calls == 1, "Closing and reopening the panel keeps the reading that started")
        await closing.finish()
    }

    // MARK: Finished readings, saves and timers

    private static func checkFinishedReadingsLeaveMemory(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1, autostart: false)
        let readings = stage.readings()
        let id = stage.ids[0]
        let search = Task { try await readings.searchText(for: id) }
        try await waitUntil("background reading") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(0))
        let text = try? await search.value
        try check(text == stage.text(0) && stage.hasSavedReading(0), "A background reading gives search its text once it is saved")
        // A different saved reading tells the file apart from a result kept in memory.
        var file = stage.reading(0)
        file.text = "FROM THE FILE"
        _ = try stage.store.saveReading(file, for: id)
        let pixels = try await stage.store.image(for: id)
        let updates = UpdateList()
        readings.watch(id, pixels: pixels) { updates.add($0) }
        try await waitUntil("saved reading") { !updates.all.isEmpty }
        try check(updates.all == [.document(file)] && stage.document.calls == 1,
                  "A saved reading leaves memory, and its image then opens from the file without being read again")
        readings.stopWatching(id)
        try FileManager.default.removeItem(at: stage.folder(0).appending(path: SavedReading.fileName))
        readings.watch(id, pixels: pixels) { updates.add($0) }
        try await waitUntil("reading again") { stage.document.waiting == 1 }
        try check(stage.document.calls == 2, "If the saved file is gone, the image is read again")
        readings.stopWatching(id)
        await stage.finish()
    }

    private static func checkSearchWithoutPicture(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1, autostart: false)
        let readings = stage.readings()
        let id = stage.ids[0]
        readings.watch(id, pixels: try await stage.store.image(for: id)) { _ in }
        try await waitUntil("reading of the open image") { stage.document.waiting == 1 }
        // Search can't open a damaged picture, so it can only use the reading that is running.
        try Data("not a picture".utf8).write(to: stage.folder(0).appending(path: "image.png"))
        let search = Task { try await readings.searchText(for: id) }
        try await settle()
        stage.document.answer(with: stage.reading(0))
        let text = try? await search.value
        try check(text == stage.text(0) && stage.document.calls == 1, "Search waits for a reading that is running without opening the picture again")
        readings.stopWatching(id)
        await stage.finish()
    }

    private static func checkSaveOrder(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2, autostart: false)
        let readings = stage.readings()
        let id = stage.ids[0]
        let updates = UpdateList()
        readings.watch(id, pixels: try await stage.store.image(for: id)) { updates.add($0) }
        try await waitUntil("reading") { stage.document.waiting == 1 }
        // Holding search's lock keeps the reading's save waiting at its search row.
        let lock = try HeldLock(stage.directory.appending(path: ".search-lock"))
        defer { lock.release() }
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("result before the save", timeout: .seconds(5)) { updates.all == [.document(stage.reading(0))] }
        try check(!stage.hasSavedReading(0), "The panel gets a reading before it is saved")
        let box = CGRect(x: 10, y: 10, width: 50, height: 20)
        let table = DocumentTable(id: "legacy", rows: [["Cell"]], bounds: box, rowBounds: [box], columnBounds: [box])
        var recovered = stage.reading(0)
        recovered.tables = [table]
        let replacing = Task { await readings.saveRecoveredTables([table], replacing: [], for: id) }
        try await settle()
        lock.release()
        try check(await replacing.value, "Table recovery still belongs to the reading that requested it")
        // Give a first save that didn't wait its turn the time to land.
        try await settle(0.3)
        guard case .reading(let saved)? = try stage.store.savedReading(for: id) else { throw CheckFailure("No saved reading.") }
        try check(saved == recovered, "Replacing a saved reading waits for the image's first save, so that save can't overwrite it")
        readings.stopWatching(id)

        // The table lookup started against an earlier layout, then a fresh reading arrived before the lookup finished.
        let retryID = stage.ids[1]
        readings.watch(retryID, pixels: try await stage.store.image(for: retryID)) { _ in }
        try await waitUntil("fresh reading running") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(1))
        try await waitUntil("fresh layout saved") { stage.hasSavedReading(1) }
        let stillCurrent = await readings.saveRecoveredTables([], replacing: [table], for: retryID)
        guard case .reading(let kept)? = try stage.store.savedReading(for: retryID) else { throw CheckFailure("Missing fresh layout.") }
        try check(!stillCurrent && kept == stage.reading(1),
                  "Delayed table recovery from an earlier layout cannot replace a newer saved reading")
        var merged = stage.reading(1)
        merged.tables = [table]
        let restored = await readings.saveRecoveredTables([table], replacing: [], for: retryID)
        guard case .reading(let patched)? = try stage.store.savedReading(for: retryID) else { throw CheckFailure("Missing merged layout.") }
        try check(try restored && patched == merged && stage.store.searchTranscriptIDs(TranscriptIndex.normalize(merged.text)).contains(retryID),
                  "A compatible legacy table keeps its identity while the newer OCR text, letter positions and search survive")
        readings.stopWatching(retryID)
        await stage.finish()
    }

    private static func checkTimers(_ root: URL) async throws {
        let clock = ManualReadingClock()
        let outcome = await Deadline.run(seconds: 50, clock: clock) { 7 }
        try await settle()
        guard case .finished(.success(7)) = outcome else { throw CheckFailure("The work under a time limit didn't finish.") }
        try check(clock.cancelled(until: 50) == 1, "A time limit stops waiting once its work is done")

        let stage = try await ReadingStage(root, images: 1)
        try await stage.open(0)
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("document") { stage.model.result?.fragmentMap != nil }
        try check(stage.clock.cancelled(until: ImageReadings.readingLimit) == 1, "A reading's two-minute limit stops waiting once the reading is done")
        await stage.finish()
    }

    // MARK: Deleting, trimming, clearing, quitting and updating during a reading

    private static func checkRemovalAndQuit(_ root: URL) async throws {
        let deleting = try await ReadingStage(root.appending(path: "delete"), images: 2)
        try await deleting.open(0)
        await deleting.model.removeImages([deleting.ids[0]])
        deleting.document.answer(with: deleting.reading(0), width: deleting.width(0))
        try await settle(0.3)
        try check(!FileManager.default.fileExists(atPath: deleting.folder(0).path), "A result that arrives after its image was deleted isn't saved")
        await deleting.finish()

        let trimming = try await ReadingStage(root.appending(path: "trim"), images: 3)
        try await trimming.open(0)
        await trimming.model.requestImageLimit(1)
        await trimming.model.confirmStorageChange()
        try await waitUntil("trimmed") { trimming.model.historyEntries.count == 1 }
        trimming.document.answer(with: trimming.reading(0), width: trimming.width(0))
        try await settle(0.3)
        try check(trimming.model.activeHistoryID == nil && !FileManager.default.fileExists(atPath: trimming.folder(0).path),
                  "An open image trimmed from history closes, and its result isn't saved")
        await trimming.finish()

        let clearing = try await ReadingStage(root.appending(path: "clear"), images: 1)
        try await clearing.open(0)
        await clearing.model.requestClearHistory()
        await clearing.model.confirmStorageChange()
        try await waitUntil("cleared") { clearing.model.historyEntries.isEmpty }
        clearing.document.answer(with: clearing.reading(0))
        try await settle(0.3)
        try check(!FileManager.default.fileExists(atPath: clearing.folder(0).path), "Clear History during a reading leaves nothing behind")
        await clearing.finish()

        let quitting = try await ReadingStage(root.appending(path: "quit"), images: 1)
        try await quitting.open(0)
        let started = ContinuousClock.now
        await quitting.model.stopHistoryCapture()?.value
        try check(ContinuousClock.now - started < .seconds(5), "Quitting doesn't wait for a reading")
        await quitting.finish()

        let updating = try await ReadingStage(root.appending(path: "install"), images: 1)
        try await updating.open(0)
        try await waitUntil("picture shown") { updating.model.result != nil && updating.model.activeHistoryID == updating.ids[0] }
        try await updating.model.finishEditingForUpdate()
        try check(true, "Installing an update doesn't wait for a reading")
        await updating.finish()
    }

    // MARK: Saved readings

    private static func checkSavedReadings(_ root: URL) async throws {
        let first = try await ReadingStage(root, images: 1)
        try await first.open(0)
        first.document.answer(with: first.reading(0))
        try await waitUntil("first reading") { first.model.result?.fragmentMap != nil && first.hasSavedReading(0) }
        await first.finish()

        let restarted = try await ReadingStage(root, images: 0)
        try await restarted.open(0, waitForText: false)
        try await waitUntil("saved reading after a restart") { restarted.model.result?.fragmentMap != nil }
        try check(restarted.document.calls == 0 && restarted.liveText.calls == 0, "After a restart, a saved image opens without any reader")
        await restarted.finish()

        let file = first.folder(0).appending(path: SavedReading.fileName)
        try Data("damaged".utf8).write(to: file)
        let damaged = try await ReadingStage(root, images: 0)
        try await damaged.open(0, waitForText: false)
        try await waitUntil("reading after damage") { damaged.document.waiting == 1 }
        damaged.document.answer(with: damaged.reading(0))
        try await waitUntil("replaced") { if case .reading? = try? damaged.store.savedReading(for: damaged.ids[0]) { true } else { false } }
        try check(true, "A damaged saved reading is ignored, the image is read again, and the file is replaced")
        await damaged.finish()

        let newer = try newerFile(from: file)
        try newer.write(to: file)
        let later = try await ReadingStage(root, images: 0)
        try await later.open(0, waitForText: false)
        try await waitUntil("reading for a newer file") { later.document.waiting == 1 }
        later.document.answer(with: later.reading(0))
        try await waitUntil("result shown") { later.model.result?.fragmentMap != nil }
        try await settle(0.2)
        try check((try? Data(contentsOf: file)) == newer, "A file from a newer build is ignored but kept")
        await later.finish()
    }

    private static func newerFile(from file: URL) throws -> Data {
        guard case .reading(let reading) = SavedReading.decode(try Data(contentsOf: file)) else {
            throw CheckFailure("No saved reading to copy.")
        }
        var saved = SavedReading(reading)
        saved.version = SavedReading.currentVersion + 1
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try (encoder.encode(saved) as NSData).compressed(using: .lzfse) as Data
    }

    /// No reader makes a table without rows. Table does nothing for one, and a saved reading that holds one is damaged.
    private static func checkTablesWithoutRows(_ root: URL) async throws {
        let bounds = CGRect(x: 10, y: 40, width: 180, height: 36)
        let first = try await ReadingStage(root, images: 1)
        var reading = first.reading(0)
        reading.tables = [DocumentTable(id: "no rows", rows: [], bounds: bounds, rowBounds: [], columnBounds: [bounds])]
        try await first.open(0)
        first.document.answer(with: reading)
        let file = first.folder(0).appending(path: SavedReading.fileName)
        try await waitUntil("the table") { first.model.tables.count == 1 && FileManager.default.fileExists(atPath: file.path) }
        first.model.selectTable()
        try check(!first.model.isSelectingCells && first.model.previewRowIndices.isEmpty, "Choosing Table for a table without rows does nothing")
        await first.finish()

        let restarted = try await ReadingStage(root, images: 0)
        try await restarted.open(0, waitForText: false)
        try? await waitUntil("the saved reading", timeout: .seconds(5)) {
            restarted.document.waiting == 1 || restarted.model.result?.document != nil
        }
        try check(restarted.document.waiting == 1 && restarted.model.result?.document == nil,
                  "A saved reading with a table without rows counts as damaged, so the picture is read again")
        restarted.document.answer(with: restarted.reading(0))
        try await waitUntil("the new reading") { restarted.model.result?.document != nil && restarted.hasSavedReading(0) }
        try check(restarted.model.tables.isEmpty, "Its new reading replaces the file")
        await restarted.finish()
    }

    /// Values that no build writes into a saved selection: a drag number as large as a number can be, and rows that the table
    /// doesn't have.
    private static func checkDamagedSelections(_ root: URL) async throws {
        let drags = try await ReadingStage(root.appending(path: "drag"), images: 1)
        let map = FragmentMap(drags.reading(0))
        guard let alpha = map.span(in: 0..<5), let beta = map.span(in: 6..<10) else { throw CheckFailure("No letters to drag.") }
        try drags.store.saveSelection(SavedSelection(fragments: [SelectedFragment(alpha, drag: .max)]), for: drags.ids[0])
        try await drags.open(0)
        drags.document.answer(with: drags.reading(0))
        try await waitUntil("the saved piece") { drags.model.result?.fragmentMap != nil && drags.model.fragments.count == 1 }
        drags.model.commitFragment(beta, additive: true)
        try check(drags.model.fragments.count == 2, "A saved drag number as large as a number can be doesn't stop the next drag")
        await drags.finish()

        let cells = try await ReadingStage(root.appending(path: "rows"), images: 1)
        let rows = [CGRect(x: 10, y: 40, width: 180, height: 18), CGRect(x: 10, y: 58, width: 180, height: 18)]
        let columns = [CGRect(x: 10, y: 40, width: 90, height: 36), CGRect(x: 100, y: 40, width: 90, height: 36)]
        guard let table = DocumentTable(rows: [["A", "B"], ["C", "D"]], bounds: CGRect(x: 10, y: 40, width: 180, height: 36),
                                        rowBounds: rows, columnBounds: columns) else { throw CheckFailure("No table.") }
        var reading = cells.reading(0)
        reading.tables = [table]
        var selection = TableSelection(tableID: table.id)
        selection.rows = [-1_000_000, 0, 1]
        selection.columns = 0...1
        try cells.store.saveSelection(SavedSelection(tableSelection: selection), for: cells.ids[0])
        try await cells.open(0)
        cells.document.answer(with: reading)
        try await waitUntil("the saved cells") { cells.model.isSelectingCells }
        // AppKit's run loop would catch an exception in Delete, and the main thread would then do nothing more. So the deadline
        // waits on another thread, and the checks fail instead of waiting for ever.
        let deadline = DispatchWorkItem { @Sendable in
            print("FAIL Delete stopped at a saved row that the table doesn't have.")
            exit(1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
        let removed = cells.model.removeNewestSelection()
        deadline.cancel()
        try check(removed && cells.model.tableSelection?.rows == [-1_000_000] && !cells.model.removeNewestSelection(),
                  "A saved row that the table doesn't have doesn't stop Delete, which removes only the table's own rows")
        await cells.finish()
    }

    // MARK: Work saved by earlier builds

    private static func checkOldSelections(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1)
        // A drag saved by build 28: its text and place on the image, but a character range from the fast reader.
        let boxes = [CGRect(x: 10, y: 10, width: 50, height: 20)]
        let old = SelectedFragment(FragmentSpan(range: 40..<45, text: "ALPHA", boxes: boxes, firstLine: 1))
        var draft = SavedSelection(fragments: [old])
        draft.nativeText = ""
        try stage.store.saveSelection(draft, for: stage.ids[0])
        try await stage.open(0)
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("saved drag") { stage.model.result?.fragmentMap != nil && stage.model.fragments.count == 1 }
        guard let map = stage.model.result?.fragmentMap, let overlap = map.span(in: 3..<8) else { throw CheckFailure("No span.") }
        stage.model.commitFragment(overlap, additive: true)
        try check(stage.model.selectionText == "ALPHA BE" && stage.model.fragments.count == 2,
                  "A ⌘-drag over a saved drag finds it by position and adds only the new letters")
        await stage.finish()

        let transcript = try await ReadingStage(root.appending(path: "transcript"), images: 1)
        var selection = SavedSelection(nativeText: "BETA", nativeRanges: [NSRange(location: 6, length: 4)], mode: .transcript)
        selection.nativePreview = "Beta, edited"
        try transcript.store.saveSelection(selection, for: transcript.ids[0])
        try await transcript.open(0, waitForText: false)
        try await settle()
        try check(transcript.model.selectionText == "Beta, edited", "An old transcript selection keeps its edited text while the image is read")
        // Installing an update saves the editor before its text arrives.
        try transcript.model.prepareForUpdateRelaunch()
        try check((try transcript.store.selection(for: transcript.ids[0])).nativeRanges == selection.nativeRanges,
                  "A save before the text arrives keeps the saved ranges as they are")
        transcript.document.answer(with: transcript.reading(0))
        try await waitUntil("text") { transcript.model.canCopyAll }
        try check(transcript.model.selectionText == "Beta, edited", "Once the text arrives, the old selection still has its text")
        await transcript.finish()
    }

    private static func checkDraftAfterTemporaryReading(_ root: URL) async throws {
        let ranges = [NSRange(location: 0, length: 5)]
        let draft = SavedSelection(nativeText: "ALPHA", nativeRanges: ranges, mode: .transcript, nativePreview: "Edited")
        let backup = try await ReadingStage(root.appending(path: "backup"), images: 1)
        try backup.store.saveSelection(draft, for: backup.ids[0])
        try await backup.open(0)
        backup.model.clearAllFragments()
        try await backup.clock.pass(3)
        try await waitUntil("fallback transcript") { backup.model.result?.usesBackup == true }
        backup.model.undoClearFragments()
        try check(backup.model.nativeRanges.isEmpty && backup.model.selectionText == "Edited" &&
                  (try backup.store.selection(for: backup.ids[0])).nativeRanges == ranges,
                  "Undo during a different fallback transcript keeps the original ranges on disk and highlights no unrelated words")
        backup.document.answer(with: backup.reading(0))
        try await waitUntil("document ready behind the fallback transcript") { backup.model.result?.document != nil }
        backup.model.dismissed()
        try check(backup.model.result?.analysis.transcript == backup.text(0) && backup.model.nativeRanges == ranges &&
                  backup.model.selectionText == "Edited", "Switching to the document transcript restores the saved highlight and preview")
        await backup.finish()

        let failed = try await ReadingStage(root.appending(path: "failed"), images: 1, liveText: .failing)
        try failed.store.saveSelection(draft, for: failed.ids[0])
        try await failed.open(0)
        try await waitUntil("reading before failure") { failed.document.waiting == 1 }
        failed.document.answer(failure: true)
        try await waitUntil("both readers failed with a saved draft") { failed.model.result?.readFailed == true }
        failed.model.clearAllFragments()
        failed.model.undoClearFragments()
        try failed.model.prepareForUpdateRelaunch()
        let saved = try failed.store.selection(for: failed.ids[0])
        try check(saved.nativeRanges == ranges && saved.nativePreview == "Edited",
                  "Clear, Undo and an update checkpoint preserve the saved highlight after both readers fail")
        failed.model.selectHistory(failed.ids[0])
        try await waitUntil("retry after checkpoint") { failed.document.waiting == 1 }
        failed.document.answer(with: failed.reading(0))
        try await waitUntil("highlight after retry") { failed.model.nativeRanges == ranges }
        await failed.finish()
    }

    // MARK: Search

    private static func checkSearchReplacement(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1, ready: false, indexed: false)
        try await waitUntil("Live Text indexed while the reader isn't ready") { stage.model.historySearch?.indexedCount == 1 }
        stage.model.historySearch?.query = "LIVE"
        try await waitUntil("found by Live Text's words") { stage.model.historySearch?.matches.contains(stage.ids[0]) == true }
        stage.preparation.answer(losesText: false)
        try await waitUntil("read once ready") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("search follows the document reader's text") { stage.model.historySearch?.matches.isEmpty == true }
        stage.model.historySearch?.query = "ALPHA"
        try await waitUntil("found by the document reader's words") { stage.model.historySearch?.matches.contains(stage.ids[0]) == true }
        try check(stage.hasSavedReading(0), "The document reader's text replaces Live Text's in search, and an open search follows")
        await stage.finish()
    }

    /// A new image opened the moment it arrives may already be read by search. The editor follows that reading instead of
    /// cancelling it, so the reading doesn't wait for the editor's own copy of the picture. Search still gives way for others.
    private static func checkSearchKeepsOpenedImage(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2, indexed: false, autostart: false)
        let held = HeldReader<String>()
        let cancelled = EventList()
        let picture = try await stage.store.image(for: stage.ids[0])
        let search = HistorySearch(store: stage.store) { id in
            let text = try await held.read(picture)
            if Task.isCancelled { cancelled.add(id.uuidString) }
            return text
        }
        search.updateEntries(stage.ids)
        try await waitUntil("search reads an image") { held.waiting == 1 && search.indexingID != nil }
        guard let first = search.indexingID, let second = stage.ids.first(where: { $0 != first }) else {
            throw CheckFailure("Missing images.")
        }
        search.prioritizeEditor(true, opening: first)
        held.answer(with: "FIRST")
        try await waitUntil("the opened image indexed") { search.indexedCount == 1 }
        try await settle()
        try check(cancelled.all.isEmpty && held.calls == 1,
                  "Search keeps reading the image the editor opens, and starts no other image until the editor is done")
        search.prioritizeEditor(false)
        try await waitUntil("search reads the other image") { held.waiting == 1 && search.indexingID == second }
        search.prioritizeEditor(true, opening: first)
        held.answer(with: "SECOND")
        try await waitUntil("the other reading cancelled") { cancelled.all == [second.uuidString] }
        try await settle()
        try check(search.indexedCount == 1 && search.indexingID == nil, "Search still gives way when the editor opens another image")

        search.prioritizeEditor(false)
        try await waitUntil("search retries the cancelled image") { held.waiting == 1 && search.indexingID == second }
        search.prioritizeEditor(true, opening: second)
        search.updateEntries([first])
        held.answer(with: "REMOVED")
        try await waitUntil("removing the opened image cancels its search") { search.indexingID == nil }
        let indexedIDs = try stage.store.indexedTranscriptIDs()
        try check(cancelled.all == [second.uuidString, second.uuidString] && indexedIDs == [first],
                  "Removing the image still cancels its shared search and discards the pending result")
        search.stop()
        held.releaseAll()
        await stage.finish()
    }

    private static func checkCapturedImageCatchUp(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 0, ready: false)
        try await waitUntil("empty history and cold reader") { stage.model.historySettingsReady && stage.preparation.tests == 1 }
        stage.board.clearContents()
        guard stage.board.setData(try ReadingStage.picture(number: 0), forType: .png) else { throw CheckFailure("Private pasteboard unavailable.") }
        try await waitUntil("new image indexed with Live Text") { stage.model.historySearch?.indexedCount == 1 }
        guard let id = stage.model.historyEntries.first?.id else { throw CheckFailure("Missing captured image.") }
        stage.model.historySearch?.query = "LIVE"
        try await waitUntil("Live Text matches the new image") { stage.model.historySearch?.matches.contains(id) == true }
        stage.preparation.answer(losesText: false)
        try await waitUntil("document reader catches up on the unopened capture") { stage.document.waiting == 1 }
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("the new reading replaces the old search hit") { stage.model.historySearch?.matches.isEmpty == true }
        stage.model.historySearch?.query = "ALPHA"
        try await waitUntil("the document reader's words match") { stage.model.historySearch?.matches.contains(id) == true }
        guard case .reading(let saved)? = try stage.store.savedReading(for: id) else { throw CheckFailure("Missing reading for the captured image.") }
        try check(saved.text == stage.text(0) && stage.model.activeHistoryID == nil,
                  "A screenshot captured during preparation gets a saved document reading without opening the panel")
        await stage.finish()
    }

    private static func checkSearchTextAtQuit(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 2, indexed: false, autostart: false)
        _ = try stage.store.saveTranscript(ReadingStage.liveWords, for: stage.ids[0])
        stage.start()
        try await waitUntil("search reads the other image in the background") { stage.document.waiting == 1 }
        try await stage.open(0)
        try await waitUntil("reading of the open image") { stage.document.waiting == 2 }
        stage.document.answer(with: stage.reading(0), width: stage.width(0))
        try await waitUntil("saved reading") { stage.hasSavedReading(0) }
        await stage.model.stopHistoryCapture()?.value
        try check(try stage.store.searchTranscriptIDs(TranscriptIndex.normalize(stage.text(0))).contains(stage.ids[0]),
                  "The document reader's search text is saved with its reading, so quitting right after keeps it")
        await stage.finish()
    }

    private static func checkSearchRowRetry(_ root: URL) async throws {
        let stage = try await ReadingStage(root, images: 1)
        guard let search = stage.model.historySearch else { throw CheckFailure("No search.") }
        try await waitUntil("search rows loaded") { search.indexedCount == 1 }
        // A folder in place of search's lock file makes every search write fail.
        let lock = stage.directory.appending(path: ".search-lock")
        try? FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try await stage.open(0)
        stage.document.answer(with: stage.reading(0))
        try await waitUntil("failed search write") { search.failedCount == 1 }
        let start = processorSeconds()
        try await Task.sleep(for: .milliseconds(500))
        try check(processorSeconds() - start < 0.25, "A search row that keeps failing to save isn't tried again in a loop")
        try FileManager.default.removeItem(at: lock)
        search.query = "ALPHA"
        try await waitUntil("saved with the next search", timeout: .seconds(10)) { search.matches.contains(stage.ids[0]) }
        try check(true, "The document reader's text that couldn't be saved in search is saved with the next search")
        await stage.finish()
    }

    private static func checkUnreadAfterPreparation(_ root: URL) async throws {
        // Both images got Live Text's text in a launch that quit before the reader was ready.
        let stage = try await ReadingStage(root.appending(path: "prepared"), images: 2, ready: false)
        try await waitUntil("check") { stage.preparation.tests == 1 }
        stage.preparation.answer(losesText: false)
        for count in 1...2 {
            try await waitUntil("background reading \(count)") { stage.document.calls == count && stage.document.waiting == 1 }
            for index in 0..<2 { stage.document.answer(with: stage.reading(index), width: stage.width(index)) }
        }
        try await waitUntil("saved readings") { stage.hasSavedReading(0) && stage.hasSavedReading(1) }
        let found = try (0..<2).map { try stage.store.searchTranscriptIDs(TranscriptIndex.normalize(stage.text($0))) }
        try check(found[0].contains(stage.ids[0]) && found[1].contains(stage.ids[1]),
                  "After a preparation, images with a search row but no saved reading are read once in the background")
        await stage.finish()

        let trusted = try await ReadingStage(root.appending(path: "trusted"), images: 1)
        try await waitUntil("history") { trusted.model.historySettingsReady }
        try await settle(0.3)
        try check(trusted.document.calls == 0, "When the reader was ready at launch, such an image waits until it is opened")
        await trusted.finish()

        // An earlier build saved the reading but lost the document reader's search text, so the row kept Live Text's.
        let mismatched = try await ReadingStage(root.appending(path: "mismatched"), images: 1, ready: false, indexed: false, autostart: false)
        _ = try mismatched.store.saveReading(mismatched.reading(0), for: mismatched.ids[0])
        _ = try mismatched.store.saveTranscript(ReadingStage.liveWords, for: mismatched.ids[0])
        mismatched.start()
        guard let search = mismatched.model.historySearch else { throw CheckFailure("No search.") }
        try await waitUntil("search rows loaded") { search.indexedCount == 1 }
        search.query = "LIVE"
        try await waitUntil("found by Live Text's words") { search.matches.contains(mismatched.ids[0]) }
        try await waitUntil("check") { mismatched.preparation.tests == 1 }
        mismatched.preparation.answer(losesText: false)
        try await waitUntil("an open search follows the repaired row") { search.matches.isEmpty }
        search.query = "ALPHA"
        try await waitUntil("found by the saved reading's words") { search.matches.contains(mismatched.ids[0]) }
        try check(mismatched.document.calls == 0,
                  "After a preparation, a search row that holds other text than the image's saved reading gets the reading's text")
        await mismatched.finish()
    }

    // MARK: Helpers

    static func settle(_ seconds: Double = 0.15) async throws {
        for _ in 0..<10 { await Task.yield() }
        try await Task.sleep(for: .seconds(seconds))
    }
}

/// A clock that moves only when a check moves it.
final class ManualReadingClock: ReadingClock {
    private struct Sleeper: Sendable {
        let until: Double
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let state = Mutex<(now: Double, sleepers: [Sleeper], cancelled: [Double])>((0, [], []))

    var now: Double { state.withLock { $0.now } }

    /// How many sleepers wake at `time`, so a check can wait until a timer has started before moving time on.
    func sleepers(until time: Double) -> Int { state.withLock { $0.sleepers.filter { abs($0.until - time) < 0.000_001 }.count } }

    /// How many sleepers due at `time` were cancelled. They still wake when time passes, as before.
    func cancelled(until time: Double) -> Int { state.withLock { $0.cancelled.filter { abs($0 - time) < 0.000_001 }.count } }

    func sleep(seconds: Double) async throws {
        let until = state.withLock { $0.now + seconds }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = state.withLock { state -> Bool in
                    guard seconds > 0 else { return true }
                    state.sleepers.append(Sleeper(until: until, continuation: continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.cancelled.append(until) }
        }
    }

    /// Moves time forward and wakes everything due, then lets the woken work run.
    @MainActor
    func pass(_ seconds: Double) async throws {
        let due = state.withLock { state -> [Sleeper] in
            state.now += seconds
            let due = state.sleepers.filter { $0.until <= state.now + 0.000_001 }
            state.sleepers.removeAll { $0.until <= state.now + 0.000_001 }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
        try await ReadingChecks.settle(0.05)
    }
}

/// Things that happened, in order, from any thread.
final class EventList: Sendable {
    private let list = Mutex<[String]>([])
    func add(_ event: String) { list.withLock { $0.append(event) } }
    var all: [String] { list.withLock { $0 } }
}

/// A reader that answers only when a check tells it to.
final class HeldReader<Value: Sendable>: Sendable {
    private struct Waiting: Sendable {
        let width: Int
        let continuation: CheckedContinuation<Value, any Error>
    }

    private let state = Mutex<(waiting: [Waiting], calls: Int)>(([], 0))

    var calls: Int { state.withLock { $0.calls } }
    var waiting: Int { state.withLock { $0.waiting.count } }
    func isAsked(forWidth width: Int) -> Bool { state.withLock { $0.waiting.contains { $0.width == width } } }

    func read(_ pixels: CGImage) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            state.withLock {
                $0.calls += 1
                $0.waiting.append(Waiting(width: pixels.width, continuation: continuation))
            }
        }
    }

    /// Answers one waiting read: the oldest, the one at `index`, or the one for a picture `width` pixels wide.
    func answer(with value: Value, index: Int = 0, width: Int? = nil) {
        take(index: index, width: width)?.continuation.resume(returning: value)
    }

    func answer(failure: Bool, index: Int = 0, width: Int? = nil) {
        take(index: index, width: width)?.continuation.resume(throwing: CheckFailure("A stand-in reader failed."))
    }

    /// Fails every read still waiting, so nothing is left hanging after a check.
    func releaseAll() {
        let waiting = state.withLock { state -> [Waiting] in
            defer { state.waiting = [] }
            return state.waiting
        }
        for read in waiting { read.continuation.resume(throwing: CancellationError()) }
    }

    private func take(index: Int, width: Int?) -> Waiting? {
        state.withLock { state in
            if let width {
                guard let found = state.waiting.firstIndex(where: { $0.width == width }) else { return nil }
                return state.waiting.remove(at: found)
            }
            guard state.waiting.indices.contains(index) else { return nil }
            return state.waiting.remove(at: index)
        }
    }
}

/// A stand-in preparation of the document reader.
@MainActor
final class PreparationStandIn {
    var remembered: String?
    private let held = HeldReader<Bool>()
    private let discarded = CallCounter()
    /// A warm-up that waits for the check, or none: the default step that does nothing.
    private let warming: HeldReader<Bool>?
    var tests: Int { held.calls }
    var discards: Int { discarded.calls }
    var warmUps: Int { warming?.calls ?? 0 }

    init(remembered: String?, warmingUp: Bool = false) {
        self.remembered = remembered
        warming = warmingUp ? HeldReader() : nil
    }

    var steps: ReaderReadiness.Steps {
        let held = held, discarded = discarded, warming = warming
        let blank = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
        var steps = ReaderReadiness.Steps(losesText: {
            guard let blank else { return false }
            return try await held.read(blank)
        }, discardPreparation: { discarded.add() }, currentBuild: { ReadingStage.build },
           rememberedBuild: { [weak self] in self?.remembered }, remember: { [weak self] in self?.remembered = $0 })
        if let warming, let blank { steps.warmUp = { _ = try await warming.read(blank) } }
        return steps
    }

    func answer(losesText: Bool) { held.answer(with: losesText) }
    func answer(failure: Bool) { held.answer(failure: failure) }
    func finishWarmUp(failing: Bool = false) {
        if failing { warming?.answer(failure: true) } else { warming?.answer(with: true) }
    }
    func releaseAll() {
        held.releaseAll()
        warming?.releaseAll()
    }
}

/// One history folder, a panel model and stand-in readers.
@MainActor
final class ReadingStage {
    enum LiveText { case working, failing, empty, unsupported, hanging }

    nonisolated static let build = "26B131"
    nonisolated static let liveWords = "LIVE TEXT WORDS"

    let directory: URL
    let board = NSPasteboard.forChecks()
    let store: HistoryStore
    let clock = ManualReadingClock()
    let document = HeldReader<TextReading>()
    let liveText = CallCounter()
    let preparation: PreparationStandIn
    private let liveMode: LiveText
    private(set) var model: PanelModel!
    private(set) var ids: [UUID] = []
    private var panelOpened = false

    init(_ directory: URL, images: Int, liveText: LiveText = .working, ready: Bool = true, remembered: String? = nil,
         indexed: Bool = true, autostart: Bool = true, warmingUp: Bool = false) async throws {
        self.directory = directory
        store = HistoryStore(directory: directory)
        liveMode = liveText
        preparation = PreparationStandIn(remembered: ready ? Self.build : remembered, warmingUp: warmingUp)
        for number in 0..<images {
            guard let entry = try await store.insert(try await ImageImport.decode(.bytes(Self.picture(number: number))),
                                                     at: Date(timeIntervalSinceReferenceDate: Double(1_000 + number))) else {
                throw CheckFailure("Could not save a picture.")
            }
            // A search row keeps background indexing from reading the image unless a check wants it to.
            if indexed { _ = try store.saveTranscript("indexed", for: entry.id) }
        }
        ids = try await store.snapshot().entries.map(\.id).reversed()
        if autostart { start() }
    }

    func start() {
        guard model == nil else { return }
        model = PanelModel(pasteboard: board, historyStore: store, readers: readers, preparation: preparation.steps)
        model.startHistory()
    }

    private var readers: TextReaders {
        let counter = liveText
        var live: (@Sendable (CGImage) async throws -> String)?
        switch liveMode {
        case .working: live = { _ in counter.add(); return Self.liveWords }
        case .empty: live = { _ in counter.add(); return "" }
        case .failing: live = { _ in counter.add(); throw CheckFailure("Live Text failed.") }
        case .unsupported: live = nil
        case .hanging: live = { _ in counter.add(); try await Task.sleep(for: .seconds(86_400)); return "" }
        }
        let document = document
        return TextReaders(document: { try await document.read($0) }, liveText: live, clock: clock)
    }

    /// The readings of this history on their own, without a panel, for a stage made with `autostart: false`.
    func readings() -> ImageReadings {
        let readings = ImageReadings(store: store, readers: readers, readiness: ReaderReadiness(steps: preparation.steps, clock: clock))
        readings.keep(Set(ids))
        return readings
    }

    func open(_ index: Int, waitForText: Bool = false) async throws {
        try await waitUntil("history") { model.historySettingsReady && model.historyEntries.contains { $0.id == ids[index] } }
        model.selectHistory(ids[index])
        if !panelOpened {
            panelOpened = true
            model.opened()
        }
        try await waitUntil("image \(index)") { model.activeHistoryID == ids[index] && model.result != nil }
        if waitForText { try await waitUntil("text of image \(index)") { model.canCopyAll } }
    }

    func finish() async {
        document.releaseAll()
        preparation.releaseAll()
        await model?.finishHistory()
        board.releaseGlobally()
    }

    func width(_ index: Int) -> Int { 200 + 10 * index }
    func size(_ index: Int) -> CGSize { CGSize(width: width(index), height: 80) }
    func text(_ index: Int) -> String { index == 0 ? "ALPHA BETA" : "IMAGE \(index) WORDS" }
    func folder(_ index: Int) -> URL { directory.appending(path: "entry-\(ids[index].uuidString)") }

    func hasSavedReading(_ index: Int) -> Bool {
        if case .reading? = try? store.savedReading(for: ids[index]) { return true }
        return false
    }

    /// One line at the top left, 10 by 20 pixels per letter.
    func reading(_ index: Int) -> TextReading {
        let text = text(index)
        let boxes = text.enumerated().map { $0.element == " " ? CGRect.null : CGRect(x: 10 + CGFloat($0.offset) * 10, y: 10, width: 10, height: 20) }
        let line = TextReading.Line(text: text, boxes: boxes, bounds: CGRect(x: 10, y: 10, width: CGFloat(text.count) * 10, height: 20),
                                    direction: CGVector(dx: 1, dy: 0), wraps: false, paragraph: 0, selectable: true, start: 0)
        return TextReading(size: size(index), text: text, lines: [line], tables: [], links: [])
    }

    /// A plain picture whose width tells the stand-in reader which image it is.
    static func picture(number: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200 + 10 * number, pixelsHigh: 80, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Could not draw a picture.") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: 80).fill()
        NSColor(calibratedHue: CGFloat(number % 7) / 7, saturation: 0.8, brightness: 0.7, alpha: 1).setFill()
        NSRect(x: 4 + number * 3, y: 4, width: 20, height: 20).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not encode a picture.") }
        return png
    }
}

/// A history or search lock held by a check, as another running copy would hold it.
final class HeldLock {
    private var descriptor: Int32

    init(_ file: URL) throws {
        descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { throw CheckFailure("Could not hold \(file.lastPathComponent).") }
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

/// What the readings told one watcher, in order.
@MainActor
final class UpdateList {
    private(set) var all: [ImageReadings.Update] = []
    func add(_ update: ImageReadings.Update) { all.append(update) }
}

/// CPU time this process has used, in seconds.
func processorSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// CPU time that the main thread has used. Unlike time on a clock, it hardly changes when the Mac is busy.
@MainActor
func mainThreadTime() -> Duration { .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) }

final class CallCounter: Sendable {
    private let count = Mutex(0)
    var calls: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}
