import AppKit

/// The picture side of the list: pins and limits, copying, deleting, and the monitor that collects pictures, texts and files.
/// Stand-in readers answer at once.
@MainActor
enum PinChecks {
    static func run(directory: URL) async throws {
        try await checkLimits(directory.appending(path: "limits"))
        try await checkLargestLimit(directory.appending(path: "largest"))
        try await checkOverLimit(directory.appending(path: "over-limit"))
        try await checkLimitWrittenBack(directory.appending(path: "written-back"))
        try await checkLimitSetAgain(directory.appending(path: "set-again"))
        try await checkOnePictureTooMany(directory.appending(path: "one-too-many"))
        try await checkTwoStores(directory.appending(path: "two-stores"))
        try await checkRememberedList(directory.appending(path: "remembered"))
        try await checkOldFormat(directory.appending(path: "old-format"))
        try await checkOldLimit(directory.appending(path: "old-limit"))
        try await checkCopyPicture(directory.appending(path: "copy"))
        try await checkClockSetBack(directory.appending(path: "clock"))
        try await checkSavingAndText(directory.appending(path: "save"))
        try await checkRemoval(directory.appending(path: "remove"))
        try await checkReports(directory.appending(path: "reports"))
        try checkMonitor(directory.appending(path: "files"))
        try checkNoticedTimes()
        try await checkPolling()
        try await checkAlerts()
        try checkExcludedApps()
        try checkAnnouncedApps()
        try checkSources()
        try await checkSavedSources(directory.appending(path: "sources"))
        try await checkPausesAndRestarts(directory.appending(path: "collect"))
        try await checkPicturesBeforeLaunch(directory.appending(path: "before-launch"))
        try await checkOwnCopies(directory.appending(path: "own"))
        try await checkNewLogin(directory.appending(path: "login"))
        try await checkCrashes(directory.appending(path: "crashes"))
        try await checkQuitWithAStuckPicture(directory.appending(path: "quit"))
        try await checkUpdateWithAStuckPicture(directory.appending(path: "update"))
        try await checkTwoRunningCopies(directory.appending(path: "two-copies"))
        try await checkPausesWithAnEnd(directory.appending(path: "pause-ends"))
        try await checkPausesAcrossLaunches(directory.appending(path: "pause-launches"))
        try await checkCopiesAroundTheEnd(directory.appending(path: "pause-around"))
        try checkJudgingCopies(directory.appending(path: "pause-numbers"))
        try await checkEndsElsewhere(directory.appending(path: "pause-elsewhere"))
        try await checkSlowCopies(directory.appending(path: "pause-slow"))
        try await checkUnreadableFiles(directory.appending(path: "unreadable"))
    }

    nonisolated private static let words = "HARBOUR FERRIES"
    nonisolated private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static func makeModel(_ directory: URL, _ board: NSPasteboard) -> PanelModel {
        let readers = TextReaders(document: { pixels in
            TextReading(size: CGSize(width: pixels.width, height: pixels.height), text: words, lines: [], tables: [], links: [])
        }, liveText: nil, clock: SystemReadingClock())
        let prepared = ReaderReadiness.Steps(losesText: { false }, discardPreparation: {}, currentBuild: { ReadingStage.build },
                                             rememberedBuild: { ReadingStage.build }, remember: { _ in })
        return PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers, preparation: prepared)
    }

    private static func started(_ directory: URL, _ board: NSPasteboard) async throws -> PanelModel {
        let model = makeModel(directory, board)
        model.startHistory()
        try await waitUntil("history ready") { model.historySettingsReady }
        return model
    }

    /// Saves pictures with different pixels, oldest first.
    private static func seed(_ count: Int, in directory: URL) async throws -> [UUID] {
        let store = HistoryStore(directory: directory)
        var ids: [UUID] = []
        for number in 0..<count {
            let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: number)))
            guard let entry = try await store.insert(pixels, at: Date(timeIntervalSinceReferenceDate: Double(1_000 + number))) else {
                throw CheckFailure("Could not save a picture.")
            }
            ids.append(entry.id)
        }
        return ids
    }

    private static func copyPicture(_ number: Int, to board: NSPasteboard) throws {
        board.clearContents()
        guard board.setData(try ReadingStage.picture(number: number), forType: .png) else { throw CheckFailure("Could not copy a picture.") }
    }

    private static func copyText(_ text: String, to board: NSPasteboard) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    /// Copies a picture that isn't in history and returns its ID there.
    private static func collect(_ number: Int, in model: PanelModel, from board: NSPasteboard) async throws -> UUID {
        let known = Set(model.historyEntries.map(\.id))
        try copyPicture(number, to: board)
        try await waitUntil("picture \(number)") { model.historyEntries.first.map { !known.contains($0.id) } == true }
        return model.historyEntries[0].id
    }

    private static func texts(_ board: NSPasteboard) -> ClipCapture? { board.string(forType: .string).map { .text($0) } }

    private static func png(_ id: UUID, in directory: URL) throws -> Data {
        try Data(contentsOf: directory.appending(path: "entry-\(id)/image.png"))
    }

    private static func isOnDisk(_ id: UUID, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "entry-\(id)").path)
    }

    // MARK: Pins

    private static func checkLimits(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(4, in: directory)
        let store = HistoryStore(directory: directory)
        let model = try await started(directory, board)
        func checkList(_ condition: Bool, _ message: String) async throws {
            let saved = try await store.snapshot().entries
            let agrees = saved.elementsEqual(model.historyEntries) { $0.id == $1.id && $0.pin == $1.pin && $0.date == $1.date }
            try check(condition && agrees, message)
        }
        await model.requestImageLimit(4)
        await model.pinImage(ids[0], at: 2.5)
        try await checkList(model.historyEntries.map(\.pin) == [nil, nil, nil, 2.5], "A pin is shown and saved with its place")

        let fourth = try await collect(4, in: model, from: board)
        try await checkList(model.historyEntries.map(\.id) == [fourth, ids[3], ids[2], ids[1], ids[0]],
                  "A pinned picture doesn't use up the limit, so a new copy removes nothing")
        let fifth = try await collect(5, in: model, from: board)
        try await checkList(model.historyEntries.map(\.id) == [fifth, fourth, ids[3], ids[2], ids[0]],
                  "At the limit a new copy removes the oldest picture that isn't pinned, though the pinned one is older")

        await model.requestImageLimit(2)
        try check(model.storageConfirmation?.affectedIDs == [ids[2], ids[3]], "Lowering the limit offers to remove only unpinned pictures")
        await model.confirmStorageChange()
        try await checkList(model.historyEntries.map(\.id) == [fifth, fourth, ids[0]] && model.imageLimit == 2,
                  "Lowering the limit keeps the pinned picture on top of the new limit")

        await model.requestImageLimit(1)
        try HistoryStore(directory: directory).setPin(3, for: fourth)
        await model.confirmStorageChange()
        try check(model.storageConfirmation == nil && model.imageLimit == 1 && model.historyEntries.map(\.id) == [fifth, fourth, ids[0]],
                  "A picture pinned while a lower limit waits for confirmation is kept")

        try copyPicture(0, to: board)
        try await waitUntil("pinned picture copied again") { model.historyEntries.first?.id == ids[0] }
        try await checkList(model.historyEntries.map(\.pin) == [2.5, nil, 3], "Copying a pinned picture again keeps its pin")

        let unpinning = Task.immediate { await model.pinImage(ids[0], at: nil) }
        try check(model.historyEntries.first?.pin == nil && !model.needsHistoryTrim && model.historyNotice == nil,
                  "An unpin shows at once, and the list doesn't ask to remove pictures while it is saved")
        await unpinning.value
        try await checkList(model.historyEntries.map(\.id) == [ids[0], fourth] && !model.needsHistoryTrim,
                            "Unpinning in a full history removes the oldest picture that isn't pinned at once")
        let sixth = try await collect(6, in: model, from: board)
        try await checkList(model.historyEntries.map(\.id) == [sixth, fourth], "An unpinned picture counts again at the next copy")

        await model.requestClearHistory()
        try check(model.storageConfirmation?.affectedIDs.count == 2, "Clear History counts pinned pictures too")
        await model.confirmStorageChange()
        try check(model.historyEntries.isEmpty && !isOnDisk(fourth, in: directory), "Clear History removes pinned pictures")
        await model.finishHistory()
    }

    private static func checkLargestLimit(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 0)))
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 1002, limit: 1000)
        let store = HistoryStore(directory: directory)
        try store.setPin(1, for: ids[0])
        try store.setPin(2, for: ids[1])
        let model = try await started(directory, board)
        try check(!model.needsHistoryTrim && model.imageLimit == 1000, "Pinned pictures on top of the largest limit need no trim")
        _ = try await collect(1, in: model, from: board)
        let replaced = try await store.snapshot()
        try check(model.historyEntries.count == 1002 && !model.historyEntries.contains { $0.id == ids[2] } &&
                  replaced.entries.map(\.id) == model.historyEntries.map(\.id),
                  "At the largest limit a copy still replaces the oldest unpinned picture")
        await model.pinImage(ids[0], at: nil)
        try check(!model.needsHistoryTrim && model.historyEntries.count == 1001, "Unpinning at the largest limit leaves no picture too many")
        _ = try await collect(2, in: model, from: board)
        try check(model.historyEntries.count == 1001, "New copies are still collected after unpinning at the largest limit")
        await model.finishHistory()
    }

    /// Writes a saved limit into the index without removing anything, as an older version leaves it.
    private static func saveLimit(_ limit: Int, in directory: URL) throws {
        let index = directory.appending(path: "index.json")
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        var preferences = saved["preferences"] as? [String: Any] ?? [:]
        preferences["limit"] = limit
        saved["preferences"] = preferences
        try JSONSerialization.data(withJSONObject: saved).write(to: index, options: .atomic)
    }

    /// 2.0.0 removes nothing when a picture is unpinned in a full history, so it can leave more pictures than the limit.
    private static func checkOverLimit(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(6, in: directory)
        try saveLimit(3, in: directory)
        let store = HistoryStore(directory: directory)
        let saved = try await store.insert(ImageImport.decode(.bytes(ReadingStage.picture(number: 30))))
        let kept = try await store.snapshot().entries.map(\.id)
        try check(saved == nil && kept == Array(ids.reversed()),
                  "A history with more pictures than its limit keeps every one of them when a new picture comes")
        let model = try await started(directory, board)
        try check(model.needsHistoryTrim && model.historyNotice == "Remove the oldest pictures or keep more in Settings to save new ones.",
                  "The list then says to remove the oldest pictures or keep more in Settings")
        await model.requestImageLimit(model.imageLimit)
        try check(model.storageConfirmation?.affectedIDs == Set(ids.prefix(3)), "Removing the oldest asks to remove those beyond the limit")
        await model.confirmStorageChange()
        let new = try await collect(30, in: model, from: board)
        try check(!model.needsHistoryTrim && model.historyEntries.map(\.id) == [new, ids[5], ids[4]],
                  "After that a new picture is saved again, and pushes out only the oldest one")
        await model.finishHistory()
    }

    /// What 2.0.0 and 1.0.0 do when they read a limit above 499, the largest they know: they use 499 and save it at once. 1.0.0
    /// writes back only what it knows, as whenever it saves.
    private static func visit(as version: String, _ index: URL) throws {
        if version == "1.0.0" {
            var old = try JSONDecoder().decode(OldIndex.self, from: Data(contentsOf: index))
            if let settings = old.preferences, settings.limit > 499 {
                old.preferences = OldIndex.Settings(limit: 499, isPaused: settings.isPaused, ignoredClipboard: settings.ignoredClipboard,
                                                    clearedAt: settings.clearedAt)
            }
            try JSONEncoder().encode(old).write(to: index, options: .atomic)
            return
        }
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        var preferences = saved["preferences"] as? [String: Any] ?? [:]
        if let limit = saved["limit"] { preferences["limit"] = limit }
        guard let limit = preferences["limit"] as? Int, limit > 499 else { return }
        // While a picture is pinned, 2.0.0 keeps its own limit apart and writes its largest one where 1.0.0 looks.
        let isPinned = (saved["entries"] as? [[String: Any]] ?? []).contains { $0["pin"] != nil }
        saved["limit"] = isPinned ? 499 : nil
        preferences["limit"] = 499
        saved["preferences"] = preferences
        try JSONSerialization.data(withJSONObject: saved).write(to: index, options: .atomic)
    }

    /// What the review saw happen with only the limit raised: an older version writes back 499 beside more pictures than that,
    /// and the next copy removed every picture beyond it.
    private static func checkLimitWrittenBack(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 0)))
        for version in ["2.0.0", "1.0.0"] {
            let folder = directory.appending(path: version)
            let ids = try await HistoryChecks.seedArchive(pixels, directory: folder, count: 600, limit: 600)
            try visit(as: version, folder.appending(path: "index.json"))
            let store = HistoryStore(directory: folder)
            let saved = try await store.insert(ImageImport.decode(.bytes(ReadingStage.picture(number: 1))))
            let kept = try await store.snapshot()
            try check(saved == nil && Set(kept.entries.map(\.id)) == Set(ids) && kept.settings.limit == 499,
                      "After \(version) wrote back 499 beside 600 pictures, the next copy keeps every picture")
            let model = try await started(folder, board)
            try check(model.needsHistoryTrim && model.imageLimit == 499,
                      "After \(version) the list asks to remove the oldest pictures, and Settings shows 499")
            await model.requestImageLimit(600)
            try check(model.storageConfirmation == nil && model.imageLimit == 600 && !model.needsHistoryTrim,
                      "After \(version) the limit can be set back to 600, which removes nothing")
            let new = try await collect(2, in: model, from: board)
            let after = try await store.snapshot().entries.map(\.id)
            try check(after.count == 600 && after.first == new && !after.contains(ids[0]) && model.historyEntries.map(\.id) == after,
                      "After \(version) a new copy is saved again, and pushes out only the oldest picture")
            await model.finishHistory()
        }

        let pinned = directory.appending(path: "pinned"), index = pinned.appending(path: "index.json")
        let ids = try await HistoryChecks.seedArchive(pixels, directory: pinned, count: 600, limit: 600)
        let store = HistoryStore(directory: pinned)
        try store.setPin(1, for: ids[0])
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any]
        try check((saved?["preferences"] as? [String: Any])?["limit"] as? Int == 499 && saved?["limit"] as? Int == 600 &&
                  store.settings().limit == 600,
                  "While a picture is pinned, 1.0.0 finds 499 where it looks for the limit, and this version keeps its own 600")
    }

    /// A limit above 499 that was chosen in this version is set again at the next launch after an older version wrote back 499.
    private static func checkLimitSetAgain(_ directory: URL) async throws {
        // Each history has a clipboard of its own, as a picture noticed on one is saved at the next launch.
        let boards = (0..<3).map { _ in NSPasteboard.forChecks() }
        defer { boards.forEach { $0.releaseGlobally() } }
        let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 0)))
        let defaults = MemoryDefaults(), clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        /// Chooses the limit in Settings.
        func choose(_ limit: Int, in folder: URL, _ board: NSPasteboard) async throws {
            let model = try await started(folder, board)
            await StorageSettings(model: model, preferences: Preferences(defaults: defaults), clips: clips).limitPictures(to: limit)
            await model.finishHistory()
        }
        /// Starts Inkpluck and waits until its first look for old items is over.
        func launched(_ folder: URL, _ board: NSPasteboard) async throws -> PanelModel {
            let model = try await started(folder, board), clock = ManualReadingClock()
            let list = ClipboardModel(reader: model, clips: clips, preferences: Preferences(defaults: defaults), pasteboard: board, clock: clock)
            let looking = Task { await list.keepRemovingOldItems() }
            try await waitUntil("the first look") { clock.sleepers(until: 60) == 1 }
            looking.cancel()
            try await clock.pass(60)
            return model
        }

        let fewer = directory.appending(path: "495")
        let kept = Set(try await HistoryChecks.seedArchive(pixels, directory: fewer, count: 495, limit: 499))
        try await choose(1000, in: fewer, boards[0])
        try visit(as: "2.0.0", fewer.appending(path: "index.json"))
        let model = try await launched(fewer, boards[0])
        try check(model.imageLimit == 1000 && model.storageConfirmation == nil,
                  "After 2.0.0 wrote back 499 beside 495 pictures, the next launch sets the chosen 1000 again without asking")
        for number in 1...5 { _ = try await collect(number, in: model, from: boards[0]) }
        try check(model.historyEntries.count == 500 && Set(model.historyEntries.map(\.id)).isSuperset(of: kept),
                  "So new pictures push out none of them")
        await model.finishHistory()

        let more = directory.appending(path: "600")
        let all = Set(try await HistoryChecks.seedArchive(pixels, directory: more, count: 600, limit: 600))
        try await choose(1000, in: more, boards[1])
        try visit(as: "1.0.0", more.appending(path: "index.json"))
        let again = try await launched(more, boards[1])
        try check(again.imageLimit == 1000 && !again.needsHistoryTrim && again.historyNotice == nil,
                  "After 1.0.0 wrote back 499 beside 600 pictures, the next launch sets 1000 again, and the list asks nothing")
        let new = try await collect(6, in: again, from: boards[1])
        try check(again.historyEntries.count == 601 && again.historyEntries.first?.id == new && Set(again.historyEntries.map(\.id)).isSuperset(of: all),
                  "So saving goes on without Settings, and every picture stays")
        await again.finishHistory()

        let few = directory.appending(path: "few")
        _ = try await seed(3, in: few)
        try await choose(1000, in: few, boards[2])
        try await choose(499, in: few, boards[2])
        try visit(as: "2.0.0", few.appending(path: "index.json"))
        let same = try await launched(few, boards[2])
        try check(same.imageLimit == 499, "A limit of 499 chosen in this version is never raised")
        await same.finishHistory()
        try await choose(1000, in: few, boards[2])
        // As 2.0.0 saves a limit chosen there.
        try saveLimit(300, in: few)
        let other = try await launched(few, boards[2])
        try check(other.imageLimit == 300, "A limit other than 499 that an older version saved stays")
        await other.finishHistory()

        /// Chooses 1000 and looks for old items each minute, as Inkpluck does. While it runs, `version` opens the history once,
        /// and the next minute's look follows. Also gives what the list heard at a look before that, when nothing had changed.
        func visited(by version: String, _ folder: URL, _ board: NSPasteboard) async throws
            -> (model: PanelModel, heard: [String], stop: @MainActor () async throws -> Void) {
            let model = try await started(folder, board), clock = ManualReadingClock(), preferences = Preferences(defaults: defaults)
            await StorageSettings(model: model, preferences: preferences, clips: clips).limitPictures(to: 1000)
            let list = ClipboardModel(reader: model, clips: clips, preferences: preferences, pasteboard: board, clock: clock)
            let looking = Task { await list.keepRemovingOldItems() }
            try await waitUntil("the first look") { clock.sleepers(until: 60) == 1 }
            let heard = EventList()
            withObservationTracking { _ = model.historyEntries } onChange: { heard.add("the pictures") }
            try await clock.pass(60)
            try await waitUntil("the next look") { clock.sleepers(until: 120) == 1 }
            let before = heard.all
            try visit(as: version, folder.appending(path: "index.json"))
            try await clock.pass(60)
            try await waitUntil("the look after the visit") { clock.sleepers(until: 180) == 1 }
            return (model, before, {
                looking.cancel()
                try await clock.pass(60)
                await model.finishHistory()
            })
        }
        func limit(in folder: URL) throws -> Int { try HistoryStore(directory: folder).settings().limit }

        let running = directory.appending(path: "running-495"), runningBoard = NSPasteboard.forChecks()
        defer { runningBoard.releaseGlobally() }
        let seeded = Set(try await HistoryChecks.seedArchive(pixels, directory: running, count: 495, limit: 499))
        let visitedNow = try await visited(by: "2.0.0", running, runningBoard)
        try check(visitedNow.model.imageLimit == 1000 && limit(in: running) == 1000 && visitedNow.model.storageConfirmation == nil,
                  "While this version runs, 2.0.0 writes back 499 beside 495 pictures, and the next minute's look sets 1000 again without asking")
        for number in 1...5 { _ = try await collect(number, in: visitedNow.model, from: runningBoard) }
        try check(visitedNow.model.historyEntries.count == 500 && Set(visitedNow.model.historyEntries.map(\.id)).isSuperset(of: seeded),
                  "So new pictures push out none of them meanwhile")
        try await visitedNow.stop()

        let runningMore = directory.appending(path: "running-600"), moreBoard = NSPasteboard.forChecks()
        defer { moreBoard.releaseGlobally() }
        let seededMore = Set(try await HistoryChecks.seedArchive(pixels, directory: runningMore, count: 600, limit: 600))
        let visitedMore = try await visited(by: "1.0.0", runningMore, moreBoard)
        try check(visitedMore.model.imageLimit == 1000 && limit(in: runningMore) == 1000 && !visitedMore.model.needsHistoryTrim
                      && visitedMore.model.historyNotice == nil,
                  "While this version runs, 1.0.0 writes back 499 beside 600 pictures, and the next minute's look sets 1000 again, and the list asks nothing")
        let newest = try await collect(6, in: visitedMore.model, from: moreBoard)
        try check(visitedMore.model.historyEntries.count == 601 && visitedMore.model.historyEntries.first?.id == newest
                      && Set(visitedMore.model.historyEntries.map(\.id)).isSuperset(of: seededMore),
                  "So saving goes on meanwhile, and every picture stays")
        try await visitedMore.stop()
        try check(visitedNow.heard.isEmpty && visitedMore.heard.isEmpty,
                  "A minute's look while nothing has changed doesn't read the pictures again, so the list isn't drawn again")
        await clips.finish()
    }

    /// 2.0.0 removes no picture when one is unpinned in a full history, so after the update there is one picture too many, and this
    /// version would save no new picture. The first look after the launch removes the oldest one instead, without asking.
    private static func checkOnePictureTooMany(_ directory: URL) async throws {
        // Each history has a clipboard of its own, as a picture noticed on one is saved at the next launch.
        let boards = (0..<9).map { _ in NSPasteboard.forChecks() }
        defer { boards.forEach { $0.releaseGlobally() } }
        let defaults = MemoryDefaults(), clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "clips")))
        clips.start()
        /// Starts Inkpluck, with its window open if `open`, and waits until its first look for old items is over.
        func launched(_ folder: URL, _ board: NSPasteboard, open: Bool = false) async throws
            -> (model: PanelModel, list: ClipboardModel, clock: ManualReadingClock, stop: @MainActor () async throws -> Void) {
            let model = try await started(folder, board), clock = ManualReadingClock()
            let list = ClipboardModel(reader: model, clips: clips, preferences: Preferences(defaults: defaults), pasteboard: board, clock: clock)
            if open { list.opened() }
            let looking = Task { await list.keepRemovingOldItems() }
            try await waitUntil("the first look") { clock.sleepers(until: 60) == 1 }
            return (model, list, clock, {
                looking.cancel()
                try await clock.pass(60)
                list.closed()
                await model.finishHistory()
            })
        }

        let left = directory.appending(path: "left")
        let ids = try await seed(4, in: left)
        try saveLimit(3, in: left)
        let one = try await launched(left, boards[0])
        try check(one.model.historyEntries.map(\.id) == [ids[3], ids[2], ids[1]] && !isOnDisk(ids[0], in: left) &&
                  one.model.storageConfirmation == nil && one.model.imageLimit == 3 && one.model.historyNotice == nil,
                  "After 2.0.0 left 4 pictures beside a limit of 3, the first look removes the oldest without asking")
        let new = try await collect(30, in: one.model, from: boards[0])
        try check(one.model.historyEntries.map(\.id) == [new, ids[3], ids[2]], "So a new picture is saved again, and pushes out only the oldest one")
        try await one.stop()

        // As 2.0.0 leaves it while another picture is still pinned: its own limit apart, and 499 where 1.0.0 looks.
        let stillPinned = directory.appending(path: "pinned"), index = stillPinned.appending(path: "index.json")
        let kept = try await seed(5, in: stillPinned)
        try HistoryStore(directory: stillPinned).setPin(1, for: kept[4])
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        saved["limit"] = 3
        try JSONSerialization.data(withJSONObject: saved).write(to: index, options: .atomic)
        let pinned = try await launched(stillPinned, boards[1])
        try check(Set(pinned.model.historyEntries.map(\.id)) == Set(kept.dropFirst()) && !isOnDisk(kept[0], in: stillPinned),
                  "With another picture still pinned, the first look removes the oldest one too")
        try await pinned.stop()

        let opened = directory.appending(path: "open")
        let shown = try await seed(4, in: opened)
        try saveLimit(3, in: opened)
        let open = try await launched(opened, boards[2], open: true)
        try check(open.model.historyEntries.count == 4 && open.model.needsHistoryTrim, "No picture goes while the window is open")
        open.list.closed()
        try await open.clock.pass(60)
        try await waitUntil("the look after closing") { open.clock.sleepers(until: 120) == 1 }
        try check(open.model.historyEntries.map(\.id) == [shown[3], shown[2], shown[1]] && !open.model.needsHistoryTrim,
                  "The oldest goes at the first look after the window closes")
        try await open.stop()

        // Another running copy raises the limit while this one's window is open, and this one hasn't read the history again.
        let raised = directory.appending(path: "raised")
        let before = try await seed(4, in: raised)
        try saveLimit(3, in: raised)
        let behind = try await launched(raised, boards[5], open: true)
        let other = HistoryStore(directory: raised)
        _ = try other.apply(HistoryChange.limit(10).plan(for: before.reversed()), clipboard: HistoryClipboardVersion(boards[5]), requestedAt: .now)
        behind.list.closed()
        try await behind.clock.pass(60)
        try await waitUntil("the look after closing") { behind.clock.sleepers(until: 120) == 1 }
        try check(before.allSatisfy { isOnDisk($0, in: raised) } && other.settings().limit == 10 && behind.model.imageLimit == 10,
                  "A limit that another running copy raised meanwhile stays, and no picture goes")
        try await behind.stop()

        let two = directory.appending(path: "two")
        let more = try await seed(5, in: two)
        try saveLimit(3, in: two)
        let waiting = try await launched(two, boards[3])
        try check(waiting.model.historyEntries.count == 5 && more.allSatisfy { isOnDisk($0, in: two) } && waiting.model.needsHistoryTrim,
                  "Two pictures too many stay until the user removes the oldest in Settings")
        try await waiting.stop()

        // A full history at 499 with one picture pinned, which 1.0.0 opened: it drops the pin, and keeps the 499 it found.
        let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 0)))
        let dropped = directory.appending(path: "dropped")
        let full = try await HistoryChecks.seedArchive(pixels, directory: dropped, count: 500, limit: 499)
        try HistoryStore(directory: dropped).setPin(1, for: full[0])
        try OldIndex.visit(dropped.appending(path: "index.json"))
        let unpinned = try await launched(dropped, boards[7])
        try check(unpinned.model.imageLimit == 499 && unpinned.model.historyEntries.count == 500 && isOnDisk(full[0], in: dropped) &&
                  unpinned.model.needsHistoryTrim,
                  "After 1.0.0 dropped a pin beside 499 pictures, the picture that was pinned stays, and the list asks instead")
        try await unpinned.stop()

        let written = directory.appending(path: "written-back")
        let all = try await HistoryChecks.seedArchive(pixels, directory: written, count: 500, limit: 1000)
        Preferences(defaults: defaults).chosenImageLimit = 1000
        try visit(as: "2.0.0", written.appending(path: "index.json"))
        let restored = try await launched(written, boards[4])
        try check(restored.model.imageLimit == 1000 && restored.model.historyEntries.count == 500 && all.allSatisfy { isOnDisk($0, in: written) },
                  "Beside 500 pictures and 499 written back by 2.0.0 over a chosen 1000, the first look sets 1000 again before any picture can go")
        try await restored.stop()

        // A later version that keeps more pictures may have chosen a limit this one can't set again.
        let later = directory.appending(path: "later")
        let earlier = try await HistoryChecks.seedArchive(pixels, directory: later, count: 500, limit: 1000)
        Preferences(defaults: defaults).chosenImageLimit = 2000
        try visit(as: "2.0.0", later.appending(path: "index.json"))
        let unchanged = try await launched(later, boards[6])
        try check(unchanged.model.imageLimit == 499 && unchanged.model.historyEntries.count == 500 && earlier.allSatisfy { isOnDisk($0, in: later) },
                  "Beside 499 written back over a larger chosen limit that this version can't set again, no picture goes either")
        try await unchanged.stop()

        // That later version kept 1001 pictures, and this one reads its limit as the largest it knows.
        let larger = directory.appending(path: "larger")
        let thousand = try await HistoryChecks.seedArchive(pixels, directory: larger, count: 1001, limit: 2000)
        let clamped = try await launched(larger, boards[8])
        try check(clamped.model.imageLimit == 1000 && clamped.model.historyEntries.count == 1001 && thousand.allSatisfy { isOnDisk($0, in: larger) },
                  "Nor beside a larger limit chosen in a later version, which this one reads as 1000")
        try await clamped.stop()
        await clips.finish()
    }

    private static func checkTwoStores(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(2, in: directory)
        let model = try await started(directory, board)
        await model.requestImageLimit(2)
        // Another running copy pins the oldest picture. This one hasn't heard of it.
        let other = HistoryStore(directory: directory)
        try other.setPin(5, for: ids[0])
        let second = try await collect(2, in: model, from: board)
        let third = try await collect(3, in: model, from: board)
        let saved = try await other.snapshot()
        try check(model.historyEntries.map(\.id) == [third, second, ids[0]] && saved.entries.map(\.id) == [third, second, ids[0]],
                  "A picture that another running copy pinned is kept on disk and in the list")
        await model.requestImageLimit(3)
        try check(model.historyEntries.first { $0.id == ids[0] }?.pin == 5, "A list that missed a pin catches up at the next change")
        await model.finishHistory()

        let reopened = try await started(directory, board)
        try check(reopened.historyEntries.compactMap(\.pin) == [5], "Pins survive a restart")
        let pins = [(third, 3.0), (ids[0], 4)].map { id, pin in Task.immediate { await reopened.pinImage(id, at: pin) } }
        try check(Set(reopened.historyEntries.compactMap(\.pin)) == [3, 4], "Two pins in a row both show before either is saved")
        for pin in pins { await pin.value }
        // The list is read again for the removal before the pin is saved.
        let removal = Task.immediate { await reopened.removeImages([second]) }
        await reopened.pinImage(ids[0], at: 6)
        await removal.value
        try check(reopened.historyEntries.compactMap(\.pin).contains(6), "A pin set during a removal stays in the list")
        let index = directory.appending(path: "index.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
        await reopened.pinImage(third, at: nil)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
        try check(reopened.historyEntries.first { $0.id == third }?.pin == 3 && reopened.historyNotice?.hasPrefix("Couldn’t unpin this picture.") == true,
                  "A pin that can't be removed on disk stays in the list too, with a message")
        await reopened.finishHistory()
    }

    /// The store remembers the list of pictures it last read or saved, and reads the file again only when it is another one.
    private static func checkRememberedList(_ directory: URL) async throws {
        let ids = try await seed(2, in: directory)
        let store = HistoryStore(directory: directory), index = directory.appending(path: "index.json")
        _ = try store.settings()
        try ClipChecks.rewriteUnnoticed(index) { $0.replacing("\"limit\":20", with: "\"limit\":30") }
        try check(try store.settings().limit == 20, "The list of pictures is read from disk again only once its file has changed")
        try Data(contentsOf: index).write(to: index, options: .atomic)
        try check(try store.settings().limit == 30, "A list of pictures that another running copy saved is read again")
        try store.setPin(1, for: ids[0])
        try ClipChecks.rewriteUnnoticed(index) { $0.replacing("\"isPaused\":false", with: "\"isPaused\":true ") }
        try check(try store.settings().limit == 30 && !store.settings().isPaused,
                  "What the picture store saves is the list it remembers, with its own limit while a picture is pinned")

        // A removal that another running copy began, which this one can't save as finished.
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any] ?? [:]
        saved["pendingRemoval"] = ["ids": [ids[1].uuidString], "settingsAfterRemoval": saved["preferences"] ?? [:], "clearing": false]
        try JSONSerialization.data(withJSONObject: saved).write(to: index, options: .atomic)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
        let during = try store.indexedImageIDs()
        try FileManager.default.removeItem(at: directory.appending(path: "entry-\(ids[1])"))
        let after = try store.indexedImageIDs()
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
        try check(during == Set(ids) && after == [ids[0]], "A list with a removal under way is read again until the removal is saved")

        // Two running copies, each with a store of its own, take turns at every kind of change.
        let shared = directory.appending(path: "shared")
        let stores = [HistoryStore(directory: shared), HistoryStore(directory: shared)]
        let clipboard = HistoryClipboardVersion(board: "checks", boot: "checks", version: 1)
        func shape(_ snapshot: HistoryStore.Snapshot) -> [String] {
            let settings = snapshot.settings
            return snapshot.entries.map { "\($0.id) \($0.date.timeIntervalSinceReferenceDate) \($0.pin ?? -1) \($0.byteCount)" } +
                ["\(settings.limit) \(settings.isPaused) \(settings.keepTime?.rawValue ?? "-") \(snapshot.usedBytes)"]
        }
        var missed: [Int] = []
        for step in 0..<32 {
            let store = stores[step % 2], entries = try await store.snapshot().entries
            let some = entries.isEmpty ? nil : entries[step * 5 % entries.count]
            switch step % 8 {
            case 0, 1, 2:
                let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: 40 + step)))
                _ = try await store.insert(pixels, at: Date(timeIntervalSinceReferenceDate: Double(2_000 + step)))
            case 3: if let some { try store.setPin(Double(step), for: some.id) }
            case 4: if let pinned = entries.first(where: { $0.pin != nil }) { try store.setPin(nil, for: pinned.id) }
            case 5: if let some { _ = try store.promote(some.id) }
            case 6:
                if let some {
                    _ = try store.apply(HistoryChange.remove([some.id]).plan(for: entries.map(\.id)), clipboard: clipboard, requestedAt: .now)
                }
            default:
                switch step / 8 {
                case 0: _ = try store.setPaused(true, clipboard: clipboard)
                case 1: try store.setKeepTime(.month)
                case 2: _ = try store.setPaused(false, clipboard: clipboard)
                default:
                    let plan = HistoryChange.limit(3).plan(for: entries.map(\.id), pinned: Set(entries.filter { $0.pin != nil }.map(\.id)))
                    _ = try store.apply(plan, clipboard: clipboard, requestedAt: .now)
                }
            }
            let fresh = try await HistoryStore(directory: shared).snapshot()
            for store in stores where shape(try await store.snapshot()) != shape(fresh) { missed.append(step) }
        }
        try check(missed.isEmpty, "Two picture stores on one folder, as two running copies have, always see each other's changes" +
                  (missed.isEmpty ? "" : ", but not at steps \(missed)"))
    }

    /// The index as Inkpluck 1.0.0 reads and writes it.
    struct OldIndex: Codable {
        struct Record: Codable {
            let id: UUID
            var date: Date
            let fingerprint: String
        }
        struct Settings: Codable {
            let limit: Int
            let isPaused: Bool
            let ignoredClipboard: HistoryClipboardVersion?
            let clearedAt: HistoryMoment?
        }
        var entries: [Record]
        var activeID: UUID?
        var preferences: Settings?

        /// What 1.0.0 does to an index when it saves anything: it writes back only what it knows.
        static func visit(_ index: URL) throws {
            try JSONEncoder().encode(JSONDecoder().decode(OldIndex.self, from: Data(contentsOf: index))).write(to: index, options: .atomic)
        }
    }

    private static func checkOldFormat(_ directory: URL) async throws {
        let ids = try await seed(3, in: directory)
        let index = directory.appending(path: "index.json")
        let before = try JSONDecoder().decode(OldIndex.self, from: Data(contentsOf: index))
        let store = HistoryStore(directory: directory)
        try store.setKeepTime(.day)
        try store.setPin(-1, for: ids[1])
        let records = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any]
        let keys = (records?["entries"] as? [[String: Any]])?.map { Set($0.keys) }
        let old: Set = ["id", "date", "fingerprint"]
        try check(keys == [old, old.union(["pin"]), old], "Only a pinned picture's record differs from the old format")

        // 1.0.0 opens the index, and writes it again without the pin.
        let opened = try JSONDecoder().decode(OldIndex.self, from: Data(contentsOf: index))
        try check(opened.entries.map(\.id) == before.entries.map(\.id) &&
                  opened.entries.map(\.fingerprint) == before.entries.map(\.fingerprint),
                  "Inkpluck 1.0.0 can read an index with a pin")
        try OldIndex.visit(index)
        let returned = try await store.snapshot()
        try check(returned.entries.map(\.id) == ids.reversed() && returned.entries.allSatisfy { $0.pin == nil },
                  "An index rewritten by 1.0.0 keeps every picture and has lost only the pin")
        try check(returned.settings.keepTime == nil, "With the pins goes the time to keep items, so that no picture that was pinned goes for its age")
        try store.setKeepTime(.week)
        try String(contentsOf: index, encoding: .utf8).replacing("\"week\"", with: "\"decade\"").write(to: index, atomically: true, encoding: .utf8)
        try check(store.settings().keepTime == .forever, "A choice of a later version can be read, and keeps everything")
        try store.setPin(4, for: ids[0])
        try check((try await store.snapshot()).entries.map(\.pin) == [nil, nil, 4], "Pictures from an old index can be pinned")
        try store.setKeepTime(.week, keeping: [ids[0]: 1, ids[1]: -1, UUID(): 2])
        let pins = try await store.snapshot().entries.map(\.pin)
        try check(pins == [nil, -1, 4] && store.settings().keepTime == .week,
                  "With a new time the pins that the list shows come back, and one that is on disk stays in its place")
    }

    private static func checkOldLimit(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(6, in: directory)
        let model = try await started(directory, board)
        /// What 1.0.0 would remove at the next copy, as it goes by the limit it finds and not by pins.
        func lost() throws -> Int {
            let index = try JSONDecoder().decode(OldIndex.self, from: Data(contentsOf: directory.appending(path: "index.json")))
            return index.entries.dropFirst((index.preferences?.limit ?? HistorySettings().limit) - 1).count
        }
        func savedLimit() throws -> Int { try HistoryStore(directory: directory).settings().limit }

        for number in 0..<3 { await model.pinImage(ids[number], at: Double(number)) }
        await model.requestImageLimit(3)
        try check(try lost() == 0 && savedLimit() == 3 && model.imageLimit == 3 && model.historyEntries.count == 6,
                  "Going back to 1.0.0 with pins on top of the limit removes nothing, and the user's own limit comes back")
        await model.requestImageLimit(2)
        await model.confirmStorageChange()
        try check(try lost() == 0 && savedLimit() == 2 && model.historyEntries.count == 5,
                  "So it is for a limit that is changed while something is pinned")
        await model.setAutomaticCollection(false)
        await model.setAutomaticCollection(true)
        let seventh = try await collect(7, in: model, from: board)
        try check(try lost() == 0 && savedLimit() == 2 && model.historyEntries.count == 5, "And after a pause and the next copy")

        for id in ids[0..<3] { await model.pinImage(id, at: nil) }
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appending(path: "index.json"))) as? [String: Any]
        try check((index?["preferences"] as? [String: Any])?["limit"] as? Int == 2 && index?["limit"] == nil && savedLimit() == 2,
                  "Once nothing is pinned, 1.0.0 finds the user's own limit")
        let eighth = try await collect(8, in: model, from: board)
        try check(model.historyEntries.map(\.id) == [eighth, seventh] && model.imageLimit == 2, "The next copy then keeps to it")
        await model.finishHistory()
    }

    // MARK: Copying, saving and deleting

    private static func checkCopyPicture(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(3, in: directory)
        let store = HistoryStore(directory: directory)
        let model = try await started(directory, board)
        await model.pinImage(ids[0], at: 1)
        let start = Date()
        let original = try png(ids[0], in: directory)
        try check(await model.copyPicture(ids[0]), "Copying a saved picture succeeds")
        try check(board.data(forType: .png) == original && board.types?.contains(ImageImport.historyCopyType) == true,
                  "The clipboard holds the saved PNG itself, marked as Inkpluck's own copy")
        let moved = model.historyEntries[0]
        let saved = try await store.snapshot()
        try check(moved.id == ids[0] && moved.pin == 1 && moved.date >= start && moved.date <= Date() &&
                  model.historyEntries.map(\.id) == [ids[0], ids[2], ids[1]] &&
                  saved.entries.map(\.id) == model.historyEntries.map(\.id) && saved.entries[0].date == moved.date,
                  "A copied picture moves to the top with the current date, on disk too, and keeps its pin")

        // A picture saved before the clock was set back.
        let future = Date(timeIntervalSinceNow: 3_600)
        _ = try await store.insert(ImageImport.decode(.bytes(ReadingStage.picture(number: 1))), at: future)
        let onTop = await model.copyPicture(ids[2])
        let order = try await store.snapshot().entries.map(\.id)
        try check(onTop && order == [ids[2], ids[1], ids[0]], "A copied picture goes above one whose date is in the future")

        let overtaken = Task.immediate { await model.copyPicture(ids[1]) }
        copyText("newer text", to: board)
        let version = board.changeCount
        let overwritten = await overtaken.value
        let unchanged = try await store.snapshot().entries.map(\.id)
        try check(!overwritten && board.changeCount == version && board.string(forType: .string) == "newer text" && unchanged == order,
                  "Something copied meanwhile stays on the clipboard, and the picture keeps its place")

        // Quitting right after a copy.
        let last = Task.immediate { await model.copyPicture(ids[1]) }
        await model.finishHistory()
        let finished = await last.value
        let newest = try await store.snapshot().entries[0]
        try check(finished && board.data(forType: .png) == png(ids[1], in: directory) && newest.id == ids[1],
                  "Quitting right after still copies the picture and saves its place")

        let restarted = try await started(directory, board)
        try await ReadingChecks.settle(0.5)
        try check(restarted.historyEntries.count == 3 && restarted.historyEntries.first?.id == ids[1],
                  "A picture copied from history never gets a second entry, also after a restart")
        await restarted.removeImages([ids[1]])
        let untouched = board.changeCount
        let copiedGone = await restarted.copyPicture(ids[1])
        try check(!copiedGone && board.changeCount == untouched, "A picture that is gone can't be copied")
        await restarted.finishHistory()
    }

    /// Pictures saved before the clock was set back carry later dates than the clock shows now.
    private static func checkClockSetBack(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        _ = try store.apply(HistoryChange.limit(3).plan(for: []), clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        let ahead = Date.now + 3 * 3_600
        var ids: [UUID] = []
        for number in 0..<3 {
            let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: number)))
            guard let entry = try await store.insert(pixels, at: ahead + Double(number)) else { throw CheckFailure("Could not save a picture.") }
            ids.append(entry.id)
        }
        func copied(_ number: Int) async throws -> HistoryEntry? {
            try await store.capture(ImageImport.decode(.bytes(ReadingStage.picture(number: number))), at: .now, promoteExisting: true,
                                    automaticClipboard: nil, submittedAt: .now)?.entry
        }
        let new = try await copied(3)
        var order = try await store.snapshot().entries.map(\.id)
        try check(new.map { order == [$0.id, ids[2], ids[1]] && $0.date > ahead + 2 } == true,
                  "After the clock was set back, a new picture is saved at the top of a full history, just after the later dates")
        let again = try await copied(1)
        order = try await store.snapshot().entries.map(\.id)
        try check(again?.id == ids[1] && order.first == ids[1], "A saved picture copied again goes to the top too")
        let model = try await started(directory, board)
        let latest = try await collect(4, in: model, from: board)
        try check(model.historyEntries.map(\.id) == [latest, ids[1]] + (new.map { [$0.id] } ?? []), "So does a picture copied in another app")
        await model.finishHistory()
    }

    private static func checkSavingAndText(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(2, in: directory)
        let store = HistoryStore(directory: directory)
        // An earlier build left only a search row for this one.
        _ = try store.saveTranscript("Studio   Lease", for: ids[0])
        let model = try await started(directory, board)
        try await waitUntil("saved reading") { if case .reading? = try? store.savedReading(for: ids[1]) { true } else { false } }
        let texts = (await model.transcript(of: ids[1]), await model.transcript(of: ids[0]), await model.transcript(of: UUID()))
        try check(texts.0 == words, "A picture's text comes from its saved reading, as printed")
        try check(texts.1 == "studio lease", "Without a saved reading the text comes from the search index")
        try check(texts.2 == nil, "A picture that was never read has no text")

        let target = directory.deletingLastPathComponent().appending(path: "saved.png")
        try Data("older file".utf8).write(to: target)
        try await model.savePicture(ids[0], to: target)
        try check(try Data(contentsOf: target) == png(ids[0], in: directory), "Save Image writes the saved PNG over the file that was there")
        await model.removeImages([ids[0]])
        var refused = false
        do { try await model.savePicture(ids[0], to: target) } catch { refused = true }
        try check(refused && FileManager.default.fileExists(atPath: target.path), "Saving a picture that is gone fails and leaves the file alone")
        await model.finishHistory()
    }

    private static func checkRemoval(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        var ids = try await seed(5, in: directory)
        let model = try await started(directory, board)
        ids.append(try await collect(5, in: model, from: board))
        await model.pinImage(ids[0], at: 1)
        model.opened()
        model.selectHistory(ids[0])
        try await waitUntil("open picture") { model.activeHistoryID == ids[0] && model.result != nil }

        // Two removals at once: neither waits for a confirmation or drops the other.
        let removals = [ids[0], ids[1]].map { id in Task.immediate { await model.removeImages([id]) } }
        for removal in removals { await removal.value }
        try check(Set(model.historyEntries.map(\.id)) == Set(ids[2...]) && model.storageConfirmation == nil &&
                  !isOnDisk(ids[0], in: directory) && !isOnDisk(ids[1], in: directory),
                  "Deleting removes a picture and its files without asking, pinned or not, also two in a row")
        try check(model.result == nil && model.activeHistoryID == nil, "A deleted picture closes in the reader")

        let gone = HistoryChange.remove([ids[2]]).plan(for: [ids[2]])
        _ = try HistoryStore(directory: directory).apply(gone, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        await model.removeImages([ids[2], ids[3]])
        try check(Set(model.historyEntries.map(\.id)) == [ids[4], ids[5]] && !isOnDisk(ids[3], in: directory) && model.notice == nil,
                  "Deleting two pictures still removes one after another running copy removed the other")

        // The picture on the clipboard is deleted, and Inkpluck quits before the writer gets to it.
        let removal = Task.immediate { await model.removeImages([ids[5]]) }
        await model.finishHistory()
        await removal.value
        try check(!isOnDisk(ids[5], in: directory), "Quitting right after deleting still removes the picture")
        let restarted = try await started(directory, board)
        try await ReadingChecks.settle(0.5)
        try check(restarted.historyEntries.map(\.id) == [ids[4]],
                  "A deleted picture that is still on the clipboard doesn't come back at the next launch")
        await restarted.finishHistory()
    }

    private static func checkReports(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(2, in: directory)
        let files = FileManager.default
        func image(_ id: UUID) -> String { directory.appending(path: "entry-\(id)/image.png").path }
        let model = try await started(directory, board)
        func says(_ start: String) -> Bool { model.historyNotice?.hasPrefix(start) == true }
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: image(ids[0]))
        let version = board.changeCount
        let copied = await model.copyPicture(ids[0])
        try check(!copied && board.changeCount == version && says("Couldn’t copy this picture."),
                  "A picture that can't be read isn't copied, with a message")
        try files.setAttributes([.immutable: true], ofItemAtPath: image(ids[1]))
        await model.removeImages([ids[1]])
        try files.setAttributes([.immutable: false], ofItemAtPath: image(ids[1]))
        try check(model.historyEntries.map(\.id) == ids.reversed() && says("Couldn’t delete from history."),
                  "A picture that is locked in Finder stays, and the message about it replaces the one before")
        try check(model.notice == nil, "The reader doesn't repeat what the list says")
        model.dismissed()
        try check(model.historyNotice == nil, "The message goes when the window closes")
        await model.finishHistory()

        try Data("{".utf8).write(to: directory.appending(path: "index.json"))
        let damaged = makeModel(directory, board)
        damaged.startHistory()
        try await waitUntil("damaged history") { damaged.historyNeedsRepair }
        let request = damaged.historyNotice
        _ = await damaged.copyPicture(ids[1])
        await damaged.pinImage(ids[1], at: 1)
        await damaged.removeImages([ids[1]])
        try check(request?.hasSuffix("Open Settings to repair it.") == true && damaged.historyNotice == request,
                  "Nothing that fails replaces the line that asks for a repair")
        damaged.dismissed()
        try check(damaged.historyNotice == request, "That line stays when the window closes")
        await damaged.finishHistory()
    }

    // MARK: The clipboard monitor

    /// What a monitor delivered from its own clipboard.
    @MainActor
    private final class Collector {
        let board = NSPasteboard.forChecks()
        var events: [String] = []
        var reads = 0
        var isExcluded = false
        var front: CopySource? = "com.apple.Safari"
        /// Takes over from the two above, as in the app.
        var frontApp: FrontApp?
        private(set) var sources: [CopySource?] = []
        /// When each delivered text and picture was first seen.
        private(set) var noticed: [Date] = []
        var whileReading: () -> Void = {}
        private(set) var monitor: ClipboardMonitor!

        init() {
            monitor = ClipboardMonitor(pasteboard: board, onImage: { [unowned self] _, _, source, date in
                events.append("picture")
                sources.append(source)
                noticed.append(date)
            }, onCopy: { _ in },
                                       onAccessChange: { _ in }, captureClip: { [unowned self] board in
                reads += 1
                defer { whileReading() }
                let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                return files.isEmpty ? texts(board) : .files(files)
            }, onClip: { [unowned self] clip, source, _, date in
                sources.append(source)
                noticed.append(date)
                switch clip {
                case .text(let text, _, _): events.append(text)
                case .files(let files): events.append("\(files.count) files")
                }
            }, currentSource: { [unowned self] in
                frontApp.map { $0.identifier.map(CopySource.init(rawValue:)) } ?? front
            }, isExcluded: { [unowned self] in
                frontApp?.isOne(of: Preferences.usualExcludedApps) ?? isExcluded
            })
        }

        /// Checks the clipboard now and returns what that delivered.
        func check() -> [String] {
            defer { events = [] }
            monitor.checkNow()
            return events
        }
    }

    private static func checkMonitor(_ directory: URL) throws {
        let collector = Collector()
        let board = collector.board
        defer { board.releaseGlobally() }
        copyText("Harbour Ferries", to: board)
        let delivered = collector.check()
        try check(delivered == ["Harbour Ferries"] && collector.check().isEmpty && collector.reads == 1,
                  "A copied text is delivered once and read once, however often the clipboard is checked")
        switch board.accessBehavior {
        case .default, .alwaysAllow: collector.monitor.requestAccess()
        default: throw CheckFailure("macOS restricts this check's own clipboard.")
        }
        try check(collector.events.isEmpty, "Looking at the clipboard anew after a change of access doesn't deliver the same text twice")

        try copyPicture(1, to: board)
        try check(collector.check() == ["picture"], "A copied picture is delivered without a clip")
        let item = NSPasteboardItem()
        item.setString("caption", forType: .string)
        item.setData(try ReadingStage.picture(number: 2), forType: .png)
        board.clearContents()
        board.writeObjects([item])
        try check(collector.check() == ["caption", "picture"],
                  "One copy can deliver a text and a picture, the picture last so that it is the newest")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try (1...2).map { number in
            let url = directory.appending(path: "photo-\(number).png")
            try ReadingStage.picture(number: number).write(to: url)
            return url
        }
        board.clearContents()
        board.writeObjects(files as [NSURL])
        try check(collector.check() == ["2 files", "picture", "picture"], "Copied picture files are delivered as files and as pictures")

        let reads = collector.reads
        copyText("private", to: board)
        board.setData(Data(), forType: concealed)
        try check(collector.check().isEmpty && collector.reads == reads, "A private copy isn't even read")
        // A password manager may mark its copy private only once the text is asked for.
        let marked = NSPasteboardItem()
        let provider = MarkingProvider()
        marked.setData(try ReadingStage.picture(number: 3), forType: .png)
        marked.setDataProvider(provider, forTypes: [.string])
        board.clearContents()
        board.writeObjects([marked])
        let version = board.changeCount
        let found = withExtendedLifetime(provider) { collector.check() }
        try check(found.isEmpty && collector.reads == reads + 1 && board.changeCount == version,
                  "A copy marked private while it is read delivers neither its text nor its picture")
        collector.whileReading = { copyText("newer", to: board) }
        copyText("older", to: board)
        let overtaken = collector.check()
        collector.whileReading = {}
        try check(overtaken.isEmpty && collector.check() == ["newer"], "A text replaced while it is read isn't delivered, and the newer one is")

        collector.monitor.paused = true
        copyText("while paused", to: board)
        try check(collector.check().isEmpty, "A paused monitor delivers no text")
        collector.monitor.paused = false
        collector.monitor.ignoredVersion = HistoryClipboardVersion(board)
        try check(collector.check().isEmpty, "An ignored copy delivers no text")
        collector.monitor.suspendedForUpdate = true
        copyText("during an update", to: board)
        let suspended = collector.check()
        collector.monitor.suspendedForUpdate = false
        try check(suspended.isEmpty && collector.check() == ["during an update"], "A text copied during an update is delivered afterwards")
    }

    /// An app can claim the clipboard before its copy is on it, and then take a while to hand it over.
    private static func checkNoticedTimes() throws {
        let collector = Collector()
        let board = collector.board
        defer { board.releaseGlobally() }
        let start = Date.now
        board.clearContents()
        _ = collector.check()
        let seen = Date.now
        board.setString("caption", forType: .string)
        board.setData(try ReadingStage.picture(number: 1), forType: .png)
        try check(collector.check() == ["caption", "picture"] && collector.noticed.count == 2 && collector.noticed.allSatisfy { (start...seen).contains($0) },
                  "A text and a picture come with the time when their copy was first seen, not when it could be read")
    }

    private final class MarkingProvider: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            pasteboard?.addTypes([concealed], owner: nil)
            pasteboard?.setData(Data(), forType: concealed)
            item.setString("secret", forType: type)
        }
    }

    /// The monitor's own timer. The other checks look at the clipboard when they need to.
    private static func checkPolling() async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        var checks = 0
        var monitor: ClipboardMonitor? = ClipboardMonitor(pasteboard: board, onImage: { _, _, _, _ in }, onCopy: { _ in }, onAccessChange: { _ in },
                                                          isExcluded: { checks += 1; return false })
        let start = ContinuousClock.now
        monitor?.start()
        try await waitUntil("five checks") { checks >= 5 }
        try check(.now - start >= .milliseconds(790), "The clipboard is checked again and again, but no more than five times a second")
        monitor?.stop()
        checks = 0
        try await ReadingChecks.settle(0.5)
        try check(checks == 0, "A stopped monitor doesn't check it any more")
        monitor?.start()
        try await waitUntil("two more checks") { checks >= 2 }
        weak let released = monitor
        monitor = nil
        checks = 0
        try await ReadingChecks.settle(0.5)
        try check(released == nil && checks == 0, "It can start again, and it also ends when nothing holds on to it")
    }

    /// An alert waits for its answer in a run loop of its own, and copies are saved all the while, wherever it was opened from.
    /// No alert is shown: a run loop in the same mode stands in for one, while three texts are copied in another app.
    private static func checkAlerts() async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        var saved: [String] = []
        let monitor = ClipboardMonitor(pasteboard: board, onImage: { _, _, _, _ in }, onCopy: { _ in }, onAccessChange: { _ in },
                                       captureClip: { texts($0) }, onClip: { clip, _, _, _ in
            if case .text(let text, _, _) = clip { saved.append(text) }
        })
        monitor.start()
        defer { monitor.stop() }
        let answered = EventList()
        func alert(copying name: String) -> @MainActor () -> Void {
            {
                // Something for the run loop to wait for, as an alert's window is.
                let waiting = Timer(timeInterval: 0.05, repeats: true) { _ in }
                RunLoop.current.add(waiting, forMode: .modalPanel)
                for number in 1...3 {
                    copyText("\(name) \(number)", to: board)
                    let next = Date.now + 0.6
                    while Date.now < next { _ = RunLoop.current.run(mode: .modalPanel, before: next) }
                }
                waiting.invalidate()
                answered.add(name)
            }
        }
        // Sparkle opens its alerts from work on the main queue.
        let update = alert(copying: "update")
        DispatchQueue.main.async { openAlert(update) }
        try await waitUntil("the update alert to be answered") { answered.all == ["update"] }
        try await ReadingChecks.settle(0.3)
        try check(saved == ["update 1", "update 2", "update 3"], "Every text copied while an update alert waits for an answer is saved")
        // The Save Image error opens in a task.
        let picture = alert(copying: "picture")
        Task { openAlert(picture) }
        try await waitUntil("the Save Image error to be answered") { answered.all == ["update", "picture"] }
        try await ReadingChecks.settle(0.3)
        try check(saved == ["update 1", "update 2", "update 3", "picture 1", "picture 2", "picture 3"],
                  "So is every text copied while the Save Image error waits")
    }

    private static func checkExcludedApps() throws {
        let collector = Collector()
        let board = collector.board
        defer { board.releaseGlobally() }
        // The app claims the clipboard first and puts the copy on it once the user is in another app.
        collector.isExcluded = true
        board.clearContents()
        let claimed = collector.check()
        collector.isExcluded = false
        board.setString("secret", forType: .string)
        board.setData(try ReadingStage.picture(number: 1), forType: .png)
        try check(claimed.isEmpty && collector.check().isEmpty && collector.reads == 0,
                  "A copy made while an excluded app is in front is never read, also after switching to another app")
        collector.monitor.requestAccess()
        try check(collector.events.isEmpty && collector.reads == 0, "A change of access doesn't bring back a copy from an excluded app")
        copyText("ordinary", to: board)
        try check(collector.check() == ["ordinary"], "The next copy from another app is delivered")
        collector.isExcluded = true
        _ = collector.check()
        copyText("secret right before switching apps", to: board)
        collector.isExcluded = false
        try check(collector.check().isEmpty && collector.check().isEmpty, "A copy stays out if an excluded app was in front until just before the check")
        copyText("ordinary again", to: board)
        try check(collector.check() == ["ordinary again"], "The one after it is delivered")
        collector.isExcluded = true
        collector.front = .inkpluck
        _ = collector.check()
        copyText("secret behind the window", to: board)
        try check(collector.check().isEmpty, "A copy stays out while Inkpluck's window is open over an excluded app")
        collector.isExcluded = false
        _ = collector.check()

        collector.monitor.suspendedForUpdate = true
        collector.isExcluded = true
        copyText("secret during an update", to: board)
        let suspended = collector.check()
        collector.isExcluded = false
        collector.monitor.suspendedForUpdate = false
        try check(suspended.isEmpty && collector.check().isEmpty, "A copy from an excluded app during an update stays out afterwards")
    }

    /// What macOS sends along when it announces an app.
    private final class AnnouncedApp: NSRunningApplication, @unchecked Sendable {
        private let id: String
        override var bundleIdentifier: String? { id }

        init(_ id: String) {
            self.id = id
            super.init()
        }
    }

    /// macOS announces an app a moment after it came to the front, so an announcement can arrive after a check or after the copy.
    private static func checkAnnouncedApps() throws {
        let safari = "com.apple.Safari", passwords = "com.apple.Passwords"
        let collector = Collector(), center = NotificationCenter()
        let board = collector.board
        defer { board.releaseGlobally() }
        var front = safari, asked = 0
        collector.frontApp = FrontApp(pasteboard: board, announcements: center) { asked += 1; return front }
        func announce(_ id: String) {
            center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                        userInfo: [NSWorkspace.applicationUserInfoKey: AnnouncedApp(id)])
        }
        _ = collector.check()
        front = passwords
        _ = collector.check()
        copyText("secret before any announcement", to: board)
        front = safari
        try check(collector.check().isEmpty, "Until macOS has announced an app, every check asks which one is in front")

        announce(safari)
        _ = collector.check()
        asked = 0
        for _ in 1...5 { _ = collector.check() }
        let between = asked
        copyText("ordinary", to: board)
        try check(collector.check() == ["ordinary"] && between == 0 && asked == 1, "After that, only a check that finds a new copy asks")
        announce("com.apple.mail")
        _ = collector.check()
        copyText("from a mail", to: board)
        try check(collector.check() == ["from a mail"] && collector.sources.last == "com.apple.mail" && asked == 2,
                  "In between, the announced app counts")

        front = passwords
        copyText("secret right after switching apps", to: board)
        try check(collector.check().isEmpty, "A copy stays out if an excluded app is in front, also before that is announced")
        announce(passwords)
        _ = collector.check()
        copyText("secret right before switching apps", to: board)
        front = safari
        try check(collector.check().isEmpty, "It stays out if an excluded app was announced and has just been left")
        announce(safari)
        _ = collector.check()
        front = passwords
        _ = collector.check()
        announce(passwords)
        copyText("secret around a late announcement", to: board)
        front = safari
        announce(safari)
        try check(collector.check().isEmpty && collector.check().isEmpty && collector.reads == 2,
                  "It stays out if an excluded app was announced only after the last check and has been left since")
        copyText("ordinary again", to: board)
        try check(collector.check() == ["ordinary again"], "The next copy from another app is delivered")

        // The key that Passwords puts in the menu bar is a helper app of its own.
        let helper = "com.apple.Passwords.MenuBarExtra"
        front = helper
        copyText("secret from the menu bar", to: board)
        try check(collector.check().isEmpty, "A copy stays out if a helper of an excluded app is in front, such as the key in the menu bar")
        announce(safari)
        _ = collector.check()
        announce(helper)
        copyText("secret from the menu bar again", to: board)
        front = safari
        announce(safari)
        try check(collector.check().isEmpty, "It stays out if such a helper was announced and has just been left")
        front = "com.apple.PasswordsX"
        announce(front)
        _ = collector.check()
        copyText("from an app named alike", to: board)
        try check(collector.check() == ["from an app named alike"], "An app whose identifier only starts like an excluded one's is not left out")
    }

    private static func checkSources() throws {
        let collector = Collector()
        let board = collector.board
        defer { board.releaseGlobally() }
        func source() -> CopySource? {
            _ = collector.check()
            return collector.sources.last ?? "none"
        }
        copyText("before the launch", to: board)
        try check(source() == nil, "Nobody knows where a copy from before the launch was made")
        copyText("Harbour Ferries", to: board)
        try check(source() == "com.apple.Safari", "A copy comes from the app in front")
        copyText("Old Quay", to: board)
        collector.front = "com.apple.mail"
        try check(source() == "com.apple.Safari", "If that changed since the last check, it comes from the app that was left")
        try copyPicture(1, to: board)
        try check(source() == "com.apple.mail", "So does a picture")
        // macOS adds the mark of Universal Clipboard as empty data.
        let remote = NSPasteboard.PasteboardType(CopySource.otherDevice.rawValue)
        copyText("Skerry Island", to: board)
        board.setData(Data(), forType: remote)
        try check(source() == .otherDevice, "A copy that Universal Clipboard brought comes from another device")
        try copyPicture(2, to: board)
        board.setData(Data(), forType: remote)
        try check(collector.check() == ["picture"] && collector.sources.last == .otherDevice, "So does a picture that it brought")
        copyText("secret from another device", to: board)
        board.setData(Data(), forType: remote)
        board.setData(Data(), forType: concealed)
        try check(collector.check().isEmpty, "One that is also marked private stays out")

        // Passwords marks a copied password with a method of macOS's own, which adds no type.
        let expire = NSSelectorFromString("_setExpirationDate:")
        board.clearContents()
        guard board.responds(to: expire), let expiring = board.method(for: expire),
              unsafeBitCast(expiring, to: (@convention(c) (NSPasteboard, Selector, NSDate) -> Bool).self)(
                  board, expire, Date(timeIntervalSinceNow: 60) as NSDate),
              board.setString("correct horse battery staple", forType: .string) else {
            throw CheckFailure("This macOS no longer marks a copy the way Passwords does.")
        }
        try check(collector.check().isEmpty, "A copy that macOS marks to be left out of histories still stays out")
    }

    /// The app's connections, with the texts and files that arrived.
    @MainActor
    private final class Connection {
        private(set) var texts: [String] = []
        private(set) var files: [String] = []
        private(set) var sources: [CopySource?] = []
        /// When the last text or files arrived.
        private(set) var arrival = Date.distantPast
        var isExcluded = false
        /// Until then, the app that copied doesn't hand anything over. Inkpluck waits for it on the main thread.
        var slowUntil = Date.distantPast

        func connect(_ model: PanelModel) {
            model.captureClip = { [unowned self] board in
                Thread.sleep(until: slowUntil)
                return ClipImport.capture(from: board)
            }
            model.onClip = { [unowned self] clip, source in
                arrival = .now
                sources.append(source)
                switch clip {
                case .text(let text, _, _): texts.append(text)
                case .files(let urls): files += urls.map(\.lastPathComponent)
                }
            }
            model.currentSource = { "com.apple.finder" }
            model.isExcluded = { [unowned self] in isExcluded }
        }

        /// Starts Inkpluck and gives it time to look at the clipboard.
        func launch(_ directory: URL, _ board: NSPasteboard) async throws -> PanelModel {
            let model = makeModel(directory, board)
            connect(model)
            model.startHistory()
            try await waitUntil("history ready") { model.historySettingsReady }
            try await ReadingChecks.settle(0.5)
            return model
        }
    }

    private static func checkSavedSources(_ directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        func copied(_ number: Int, from source: CopySource?) async throws -> HistoryEntry? {
            let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: number)))
            return try await store.capture(pixels, at: .now, promoteExisting: true, automaticClipboard: nil, submittedAt: .now, source: source)?.entry
        }
        func saved() async throws -> [CopySource?] { try await HistoryStore(directory: directory).snapshot().entries.map(\.source) }
        let first = try await copied(1, from: "com.apple.Safari")
        var sources = try await saved()
        try check(first?.source == "com.apple.Safari" && sources == ["com.apple.Safari"], "Where a picture was copied is saved with it")
        let second = try await copied(2, from: nil)
        sources = try await saved()
        try check(sources == [nil, "com.apple.Safari"], "Another picture's source can be unknown")
        let again = try await copied(1, from: "com.apple.Preview")
        sources = try await saved()
        try check(again?.id == first?.id && again?.source == "com.apple.Preview" && sources == ["com.apple.Preview", nil],
                  "Copied again in another app, it comes from there")
        if let second, let first { _ = (try store.promote(second.id), try store.promote(first.id)) }
        sources = try await saved()
        try check(sources == ["com.apple.Preview", nil], "Copying pictures from the list changes nothing about that")
    }

    private static func checkPausesAndRestarts(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let app = Connection()
        copyText("before launch", to: board)
        let model = makeModel(directory, board)
        app.connect(model)
        model.startHistory()
        try await waitUntil("history ready") { model.historySettingsReady }
        try await ReadingChecks.settle(0.5)
        try check(app.texts.isEmpty, "A text copied before the launch is left out, as it can come from any app")
        await model.setAutomaticCollection(false)
        copyText("while paused", to: board)
        try await ReadingChecks.settle(0.5)
        await model.setAutomaticCollection(true)
        try await ReadingChecks.settle(0.5)
        copyText("after resuming", to: board)
        try await waitUntil("text after resuming") { app.texts.last == "after resuming" }
        try check(app.texts == ["after resuming"], "Texts copied while paused stay out after resuming")

        let picture = try await collect(0, in: model, from: board)
        copyText("cleared", to: board)
        await model.requestClearHistory()
        await model.confirmStorageChange()
        try await ReadingChecks.settle(0.5)
        try check(model.historyEntries.isEmpty && !isOnDisk(picture, in: directory), "Clearing removes the picture")
        copyText("last text", to: board)
        try await waitUntil("text after clearing") { app.texts.last == "last text" }
        await model.finishHistory()

        // The user may have deleted that text from the list.
        let restarted = makeModel(directory, board)
        app.connect(restarted)
        restarted.startHistory()
        try await waitUntil("restart") { restarted.historySettingsReady }
        try await ReadingChecks.settle(0.5)
        try check(app.texts.filter { $0 == "last text" }.count == 1, "A text collected before quitting isn't collected again at the next launch")
        let again = Connection()
        again.connect(restarted)
        copyText("new text", to: board)
        try await waitUntil("new text") { !again.texts.isEmpty }
        try check(again.texts == ["new text"] && app.texts.last == "last text", "The app can connect its list after the monitor has started")

        again.isExcluded = true
        try copyPicture(1, to: board)
        try await ReadingChecks.settle(0.5)
        await restarted.finishHistory()
        let third = try await started(directory, board)
        try await ReadingChecks.settle(0.5)
        try check(restarted.historyEntries.isEmpty && third.historyEntries.isEmpty,
                  "A picture copied in an excluded app isn't saved, also not at the next launch")

        let installing = Connection()
        installing.connect(third)
        try await third.finishEditingForUpdate()
        copyText("while installing", to: board)
        try await ReadingChecks.settle(0.5)
        let during = installing.texts
        third.resumeAfterFailedUpdate()
        try check(during.isEmpty && installing.texts == ["while installing"], "A text copied while an update installs waits until that is over")
        await third.finishHistory()
    }

    /// Nobody knows which app a picture copied while Inkpluck wasn't running came from.
    private static func checkPicturesBeforeLaunch(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        try copyPicture(1, to: board)
        let first = try await started(directory, board)
        try await ReadingChecks.settle(0.5)
        try check(first.historyEntries.isEmpty, "A picture copied before the launch is left out, like a text")
        _ = try await collect(2, in: first, from: board)
        try check(first.historyEntries.count == 1, "The next one is saved")
        await first.finishHistory()

        try copyPicture(3, to: board)
        let second = try await started(directory, board)
        try await ReadingChecks.settle(0.5)
        try check(second.historyEntries.count == 1, "One copied after quitting is left out at the next launch too, also when the copy before it was saved")
        await second.finishHistory()
    }

    private static func checkOwnCopies(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let ids = try await seed(2, in: directory)
        let app = Connection()
        let model = makeModel(directory, board)
        app.connect(model)
        model.startHistory()
        try await waitUntil("history ready") { model.historySettingsReady }
        model.opened()
        model.selectHistory(ids[0])
        try await waitUntil("picture's text") { model.activeHistoryID == ids[0] && model.canCopyAll }
        model.copy(all: true)
        try await waitUntil("text from the reader") { !app.texts.isEmpty }
        try check(app.texts == [words] && model.historyEntries.map(\.id) == [ids[1], ids[0]],
                  "Text copied from the reader is collected like any other")
        try check(await model.copyPicture(ids[0]), "The picture is copied too")
        let date = model.historyEntries[0].date
        try await ReadingChecks.settle(0.5)
        try check(app.texts == [words] && model.historyEntries.map(\.id) == [ids[0], ids[1]] && model.historyEntries[0].date == date,
                  "A picture copied from history comes back neither as a text nor as a picture")
        await model.finishHistory()
    }

    /// Logging in again starts the clipboard's count from zero, so a new copy can get the number of an old one.
    private static func checkNewLogin(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        for (kind, copy) in [("text", { copyText("Harbour Ferries", to: board) }), ("picture", { try copyPicture(1, to: board) })] {
            board.clearContents()
            let old = HistoryClipboardVersion(board, version: board.changeCount + 1)
            try HistoryStore(directory: directory).ignore(old)
            let app = Connection()
            let model = try await app.launch(directory, board)
            try copy()
            try await ReadingChecks.settle(0.5)
            try check(HistoryClipboardVersion(board) == old && app.texts.count + model.historyEntries.count == 1,
                      "A \(kind) copied after logging in again is collected, also when its number is that of an old copy")
            await model.finishHistory()
        }
    }

    /// After a crash the next launch finds the same copy on the clipboard. Nothing here quits before it.
    private static func checkCrashes(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let crashed = Connection()
        let model = try await crashed.launch(directory, board)
        copyText("deleted since", to: board)
        try await waitUntil("the text") { crashed.texts == ["deleted since"] }
        try await ReadingChecks.settle(0.5)
        let next = Connection()
        let second = try await next.launch(directory, board)
        try check(next.texts.isEmpty, "A text that was collected before a crash isn't collected again, as it may have been deleted since")
        await second.finishHistory()

        crashed.isExcluded = true
        copyText("from an excluded app", to: board)
        try await ReadingChecks.settle(0.5)
        let third = try await next.launch(directory, board)
        try check(crashed.texts.count == 1 && next.texts.isEmpty,
                  "A text copied in an excluded app before a crash stays out at the next launch")
        await third.finishHistory()
        await model.finishHistory()
    }

    /// Quitting waits for the pictures copied before it, but not for ever. A picture file on a disk that has stopped answering
    /// holds up its save for as long as the disk does. Here another running copy holds the history's lock, which does the same.
    private static func checkQuitWithAStuckPicture(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = try await started(directory, board)
        let held = EventList(), done = DispatchSemaphore(value: 0), file = directory.appending(path: ".lock")
        Thread.detachNewThread {
            guard let lock = try? HeldLock(file) else { return }
            held.add("held")
            // Well beyond the time that quitting waits, so that a quit which waits for the save shows.
            _ = done.wait(timeout: .now() + 15)
            lock.release()
        }
        try await waitUntil("the lock") { held.all == ["held"] }
        try copyPicture(1, to: board)
        model.checkClipboard()
        let asked = ContinuousClock.now
        await model.stopHistoryCapture()?.value
        let waited = ContinuousClock.now - asked
        done.signal()
        await model.finishHistory()
        try check(waited > .seconds(9) && waited < .seconds(12), "Quitting waits ten seconds for a picture that can't be saved, and then goes on")
    }

    /// With an update waiting to be installed, quitting first saves the edit for it, once the pictures copied before are saved,
    /// and so does Install and Relaunch. Here the picture's save doesn't end before the check lets it.
    private static func checkUpdateWithAStuckPicture(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = try await started(directory, board)
        let held = EventList(), answers = EventList(), done = DispatchSemaphore(value: 0), file = directory.appending(path: ".lock")
        Thread.detachNewThread {
            guard let lock = try? HeldLock(file) else { return }
            held.add("held")
            _ = done.wait(timeout: .now() + 60)
            lock.release()
        }
        try await waitUntil("the lock") { held.all == ["held"] }
        try copyPicture(1, to: board)
        model.checkClipboard()
        let asked = ContinuousClock.now
        model.finishEditingForUpdate { result in
            if case .success = result { answers.add("saved") } else { answers.add("failed") }
        }
        while answers.all.isEmpty, ContinuousClock.now - asked < .seconds(15) { try await Task.sleep(for: .milliseconds(20)) }
        let waited = ContinuousClock.now - asked
        // The picture is saved after all. The update must not go on a second time then.
        done.signal()
        try await waitUntil("the picture") { model.historyEntries.count == 1 }
        await model.finishHistory()
        try await ReadingChecks.settle(0.5)
        try check(waited > .seconds(9) && waited < .seconds(12) && answers.all.first == "saved",
                  "An update waits ten seconds for a picture that can't be saved, and then goes on")
        try check(answers.all == ["saved"], "When that picture is saved after all, the update doesn't go on a second time")
    }

    private static func checkTwoRunningCopies(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let first = Connection(), second = Connection()
        let paused = try await first.launch(directory, board), other = try await second.launch(directory, board)
        await paused.setAutomaticCollection(false)
        copyText("while paused", to: board)
        try await ReadingChecks.settle(0.5)
        try check(other.automaticCollection && first.texts.isEmpty && second.texts.isEmpty,
                  "After a pause in one running copy, another that hasn't heard of it collects no text either")
        let file = directory.appending(path: "Paper birds.png")
        try Data("damaged".utf8).write(to: file)
        board.clearContents()
        board.writeObjects([file as NSURL])
        try await ReadingChecks.settle(0.5)
        try check(second.files.isEmpty, "Nor a picture file that can't be read")
        let index = directory.appending(path: "index.json"), saved = try Data(contentsOf: index)
        try Data("{".utf8).write(to: index, options: .atomic)
        copyText("while the setting can't be read", to: board)
        try await ReadingChecks.settle(0.5)
        try saved.write(to: index, options: .atomic)
        try check(second.texts.isEmpty, "Nor any text while it can't tell whether saving is paused")
        await paused.setAutomaticCollection(true)
        copyText("after resuming", to: board)
        try await waitUntil("text after resuming") { second.texts == ["after resuming"] }
        await paused.finishHistory()
        await other.finishHistory()
    }

    private static func checkPausesWithAnEnd(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let app = Connection(), store = HistoryStore(directory: directory)
        let model = try await app.launch(directory, board)
        // Not a whole number of seconds, as the end must be on time anyway.
        let end = Date.now + 1.2
        await model.setAutomaticCollection(false, pausedUntil: end)
        try check(!model.automaticCollection && model.pausedUntil == end && store.settings().isPaused, "A pause can have an end")
        copyText("during the pause", to: board)
        try await ReadingChecks.settle(end.timeIntervalSinceNow + 0.3)
        copyText("right after it", to: board)
        board.setData(try ReadingStage.picture(number: 1), forType: .png)
        try await waitUntil("a text and a picture") { !app.texts.isEmpty && model.historyEntries.count == 1 }
        try check(app.texts == ["right after it"] && model.automaticCollection && model.pausedUntil == nil && !store.settings().isPaused,
                  "It ends by itself and on time, also on disk. What was copied during it stays out, and the next copy is saved")

        await model.setAutomaticCollection(false, pausedUntil: .now + 1)
        await model.setAutomaticCollection(false)
        try await ReadingChecks.settle(2.5)
        try check(!model.automaticCollection && model.pausedUntil == nil, "During a pause its end can be taken away again")
        await model.setAutomaticCollection(false, pausedUntil: .now + 600)
        await model.setAutomaticCollection(false, pausedUntil: .now + 1)
        try await waitUntil("the nearer end", timeout: .seconds(4)) { model.automaticCollection }
        try check(true, "It can also be given one, or another one")

        // The end can't be saved, as on a full disk.
        await model.setAutomaticCollection(false, pausedUntil: .now + 0.5)
        let index = directory.appending(path: "index.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
        try await ReadingChecks.settle(2)
        let stayed = !model.automaticCollection
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
        try await waitUntil("the end after all", timeout: .seconds(4)) { model.automaticCollection }
        try check(stayed, "A pause whose end can't be saved goes on, and ends as soon as it can be")
        await model.finishHistory()
    }

    private static func checkPausesAcrossLaunches(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let first = Connection(), second = Connection()
        let paused = try await first.launch(directory, board), other = try await second.launch(directory, board)
        await paused.setAutomaticCollection(false, pausedUntil: .now + 2.5)
        let end = paused.pausedUntil
        await paused.finishHistory()
        copyText("during the pause", to: board)
        let relaunched = try await first.launch(directory, board)
        try check(!relaunched.automaticCollection && relaunched.pausedUntil == end && second.texts.isEmpty,
                  "A pause goes on after a relaunch, with the same end")
        await relaunched.finishHistory()
        try await waitUntil("the end", timeout: .seconds(4)) { end.map { $0 + HistorySettings.lateNotice < .now } == true }
        copyText("after the pause", to: board)
        try await waitUntil("the text after the pause") { second.texts == ["after the pause"] }
        try check(true, "It also ends for another running copy, when the one that was paused has quit")
        await other.finishHistory()

        let store = HistoryStore(directory: directory)
        _ = try store.setPaused(true, until: .now - 1, clipboard: HistoryClipboardVersion(board))
        try copyPicture(1, to: board)
        let late = try await first.launch(directory, board)
        try await waitUntil("resuming") { late.automaticCollection }
        try await ReadingChecks.settle(0.5)
        try check(late.historyEntries.isEmpty, "A picture that may have been copied during a pause that ended while Inkpluck was closed stays out")
        _ = try await collect(2, in: late, from: board)
        try check(late.historyEntries.count == 1, "The next one is saved")
        await late.finishHistory()

        _ = try store.setPaused(true, until: .now - 2, clipboard: HistoryClipboardVersion(board))
        let isOver = try !store.settings().refuses(HistoryClipboardVersion(board), noticedAt: .now)
        try OldIndex.visit(directory.appending(path: "index.json"))
        try check(isOver && store.settings().refuses(HistoryClipboardVersion(board), noticedAt: .now),
                  "After a visit to 1.0.0 a pause lasts until the user resumes")
    }

    /// Another running copy can notice a copy just after a pause ran out, or notice it during the pause but save it only after that.
    private static func checkCopiesAroundTheEnd(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory.appending(path: "store"))
        func copied() -> HistoryClipboardVersion {
            board.clearContents()
            return HistoryClipboardVersion(board)
        }
        func saves(_ number: Int, _ copy: HistoryClipboardVersion, noticedAt date: Date) async throws -> Bool {
            let pixels = try await ImageImport.decode(.bytes(ReadingStage.picture(number: number)))
            return try await store.insert(pixels, at: date, automaticClipboard: copy) != nil
        }
        let end = Date.now - 2
        _ = try store.setPaused(true, until: end, clipboard: copied())
        let during = copied(), last = copied()
        // The running copy that was paused has quit.
        let quit = [try await saves(1, during, noticedAt: end - 0.1), try await saves(2, last, noticedAt: end + 0.5)]
        _ = try store.setPaused(false, clipboard: copied())
        let resumed = [try await saves(3, during, noticedAt: end - 0.1), try await saves(4, last, noticedAt: end + 0.5)]
        let next = try await saves(5, copied(), noticedAt: end + 0.5), later = try await saves(6, last, noticedAt: end + 1.5)
        try check(!quit.contains(true) && !resumed.contains(true) && next && later,
                  "A picture copied during a pause that ran out stays out however late it is saved, also if it was noticed right after the end. " +
                  "One copied once the pause was ended is saved at once, and after a second every one is")
        _ = try store.setPaused(true, until: .now + 60, clipboard: copied())
        _ = try store.setPaused(false, clipboard: copied())
        try check(try await saves(7, copied(), noticedAt: .now), "When the user ends a pause, the next picture is saved at once")

        let shared = directory.appending(path: "shared")
        let first = Connection(), second = Connection()
        let paused = try await first.launch(shared, board), other = try await second.launch(shared, board)
        let damaged = directory.appending(path: "Paper birds.png"), good = directory.appending(path: "Harbour.png")
        try Data("damaged".utf8).write(to: damaged)
        try ReadingStage.picture(number: 7).write(to: good)
        let runsOut = Date.now + 1.5
        await paused.setAutomaticCollection(false, pausedUntil: runsOut)
        // Until well after the end something holds the history's lock, as a long change in a third running copy does. Only then can
        // the other one save the picture, and look at the pause for the text and the file.
        let held = EventList()
        Thread.detachNewThread {
            guard let lock = try? HeldLock(shared.appending(path: ".lock")) else { return }
            held.add("held")
            Thread.sleep(until: runsOut + HistorySettings.lateNotice + 0.2)
            lock.release()
        }
        try await waitUntil("the lock") { held.all == ["held"] }
        board.clearContents()
        board.writeObjects([damaged, good] as [NSURL])
        try await ReadingChecks.settle(0.5)
        copyText("during the pause", to: board)
        try await waitUntil("the end") { paused.automaticCollection }
        try await ReadingChecks.settle(0.5)
        try check(second.texts.isEmpty && second.files.isEmpty && other.historyEntries.isEmpty,
                  "Another running copy saves no text, picture or file that it noticed during a pause and could only look at well after it")
        copyText("after the pause", to: board)
        try await waitUntil("the text after the pause") { first.texts == ["after the pause"] && second.texts == ["after the pause"] }
        try check(true, "Both running copies save the next text")

        /// This keeps the main thread until the text is copied, so the pause can't be ended before that.
        func copyLast(at date: Date) {
            Thread.sleep(until: date)
            copyText("in the last moment", to: board)
        }
        for (number, bothKnow) in [false, true].enumerated() {
            let soon = Date.now + 0.5
            await paused.setAutomaticCollection(false, pausedUntil: soon)
            if bothKnow { _ = await other.refreshHistory() }
            copyLast(at: soon)
            try await waitUntil("end \(number)") { paused.automaticCollection && other.automaticCollection }
            try await ReadingChecks.settle(0.3)
            copyText("right after end \(number)", to: board)
            try await waitUntil("the text right after it") { [first, second].allSatisfy { $0.texts.last == "right after end \(number)" } }
        }
        try check([first, second].allSatisfy { $0.texts == ["after the pause", "right after end 0", "right after end 1"] },
                  "A text from a pause's last moment stays out, and one from right after the end is saved at once, also if both know the end")
        await paused.finishHistory()
        await other.finishHistory()
    }

    /// What a copy's number and time tell about a pause that ran out, and which pause a running copy may end.
    private static func checkJudgingCopies(_ directory: URL) throws {
        let store = HistoryStore(directory: directory)
        func copy(_ version: Int, boot: String = "today") -> HistoryClipboardVersion {
            HistoryClipboardVersion(board: "fixture", boot: boot, version: version)
        }
        let end = Date.now - 0.1
        _ = try store.setPaused(true, until: end, clipboard: copy(100))
        _ = try store.setPaused(false, ifOverBy: .now, clipboard: copy(110))
        func refuses(_ copy: HistoryClipboardVersion, noticedAt date: Date) throws -> Bool { try store.settings().refuses(copy, noticedAt: date) }
        try check(refuses(copy(110), noticedAt: end + 0.5) && !refuses(copy(111), noticedAt: end + 0.5) && refuses(copy(111), noticedAt: end - 0.1),
                  "Right after a pause, the clipboard's number tells which copies were made after it. One noticed before the end never was")
        try check(refuses(copy(111, boot: "yesterday"), noticedAt: end + 0.5) && !refuses(copy(5), noticedAt: end + 1.5),
                  "Numbers from another start of the Mac tell nothing, and after logging in again a low one stays out for no longer than a second")
        let isLeftOut = try refuses(copy(110), noticedAt: end + 60)
        try store.ignore(nil)
        try check(isLeftOut && !refuses(copy(110), noticedAt: end + 60),
                  "What was on the clipboard at the end stays out however late it is noticed, but not a copy that gets its number after logging in again")
        // Another running copy gets round to a copy from an excluded app, which it noticed during the pause.
        try store.ignore(copy(105))
        try check(refuses(copy(106), noticedAt: end + 0.5), "An older number that another running copy saves late lets nothing from the pause through")
        var settings = HistorySettings()
        settings.pauseRanOut = .now + 600
        try check(!settings.refuses(copy(1), noticedAt: .now), "If the clock was set back to before a pause's end, copies are saved")

        // What the user may have done in another running copy by the time that a pause runs out in this one.
        var isLeftAlone = true
        for (isPaused, until) in [(true, .now + 60), (true, nil), (false, nil)] as [(Bool, Date?)] {
            _ = try store.setPaused(isPaused, until: until, clipboard: copy(200))
            for settings in [try store.setPaused(false, ifOverBy: .now, clipboard: copy(210)), try store.settings()] {
                isLeftAlone = isLeftAlone && settings.isPaused == isPaused && settings.pausedUntil == until && settings.ignoredClipboard == copy(200)
            }
        }
        _ = try store.setPaused(true, until: end, clipboard: copy(300))
        let early = try store.setPaused(false, ifOverBy: end - 1, clipboard: copy(310))
        let over = try store.setPaused(false, ifOverBy: .now, clipboard: copy(320))
        try check(isLeftAlone && early.isPaused && !over.isPaused && over.pauseRanOut == end && over.clipboardAfterPause == copy(320),
                  "The end of a pause ends the one on disk only if that was over by then too, and otherwise changes nothing")
    }

    /// Two running copies know the same end, and the user goes on in the first one.
    private static func checkEndsElsewhere(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let first = Connection(), second = Connection(), store = HistoryStore(directory: directory)
        let model = try await first.launch(directory, board), other = try await second.launch(directory, board)
        func pauseBoth() async throws -> Date {
            let end = Date.now + 1.5
            await model.setAutomaticCollection(false, pausedUntil: end)
            guard await other.refreshHistory(), other.pausedUntil == end else { throw CheckFailure("The other running copy doesn't know the end.") }
            return end
        }
        var end = try await pauseBoth()
        let later = end + 600
        await model.setAutomaticCollection(true)
        await model.setAutomaticCollection(false, pausedUntil: later)
        try await ReadingChecks.settle(end.timeIntervalSinceNow + 0.5)
        copyText("during the pause", to: board)
        try await ReadingChecks.settle(0.5)
        let settings = try store.settings()
        try check(settings.isPaused && settings.pausedUntil == later && other.pausedUntil == later && first.texts.isEmpty && second.texts.isEmpty,
                  "When its own pause runs out, a running copy goes on with the one that the user has chosen in another since")

        end = try await pauseBoth()
        await model.setAutomaticCollection(true)
        copyText("after resuming", to: board)
        try await waitUntil("the text after resuming") { first.texts == ["after resuming"] }
        try await ReadingChecks.settle(end.timeIntervalSinceNow + 0.5)
        let resumed = other.automaticCollection
        _ = await other.refreshHistory()
        try await ReadingChecks.settle(0.5)
        try check(resumed && second.texts.isEmpty,
                  "If the user has resumed there, it resumes too. A text copied before that isn't saved again, as it may have been deleted since")
        copyText("later", to: board)
        try await waitUntil("a later text") { first.texts.last == "later" && second.texts.last == "later" }
        try check(second.texts == ["later"], "The next one is saved")

        // Now the other running copy only finds out when it reads the history again, which is the only way without an end.
        for until in [nil, Date.now + 600] {
            let saved = second.texts
            await model.setAutomaticCollection(false, pausedUntil: until)
            _ = await other.refreshHistory()
            let isPaused = !other.automaticCollection
            await model.setAutomaticCollection(true)
            copyText("deleted since", to: board)
            try await waitUntil("the text after resuming") { first.texts.last == "deleted since" }
            // The second time, the number on disk would let it through.
            for _ in 1...2 { _ = await other.refreshHistory() }
            try await ReadingChecks.settle(0.5)
            copyText("later", to: board)
            try await waitUntil("a later text") { [first, second].allSatisfy { $0.texts.last == "later" && $0.texts.count > saved.count } }
            try check(isPaused && other.automaticCollection && second.texts == saved + ["later"],
                      "Once it learns from the disk that a pause \(until == nil ? "without" : "with") an end is over, " +
                      "what is on the clipboard then stays out for good, and the next text is saved")
        }
        await model.finishHistory()
        await other.finishHistory()
    }

    /// A running copy that hasn't heard of a pause notices a copy during it, and the app that copied hands it over only well after
    /// the end. The running copy that was paused has quit.
    private static func checkSlowCopies(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let shared = directory.appending(path: "shared"), store = HistoryStore(directory: shared)
        let app = Connection()
        let model = try await app.launch(shared, board)
        let damaged = directory.appending(path: "Paper birds.png"), good = directory.appending(path: "Harbour.png")
        try Data("damaged".utf8).write(to: damaged)
        try ReadingStage.picture(number: 1).write(to: good)
        func copyCaptionedPicture(_ number: Int) throws {
            board.clearContents()
            board.setString("caption", forType: .string)
            board.setData(try ReadingStage.picture(number: number), forType: .png)
        }
        let copies: [() throws -> Void] = [{ try copyCaptionedPicture(2) }, { board.clearContents(); board.writeObjects([damaged, good] as [NSURL]) }]
        for copy in copies {
            let runsOut = Date.now + 0.5
            _ = try store.setPaused(true, until: runsOut, clipboard: HistoryClipboardVersion(board))
            app.slowUntil = runsOut + HistorySettings.lateNotice + 0.1
            try copy()
            try await ReadingChecks.settle(app.slowUntil.timeIntervalSinceNow + 0.5)
        }
        try check(app.texts.isEmpty && app.files.isEmpty && model.historyEntries.isEmpty,
                  "No text, picture or file is saved that was noticed during a pause and could only be read well after it")
        for copy in copies {
            _ = try store.setPaused(true, clipboard: HistoryClipboardVersion(board))
            app.slowUntil = .now + 1
            try copy()
            let copied = HistoryClipboardVersion(board)
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.5)
                _ = try? store.setPaused(false, clipboard: copied)
            }
            try await waitUntil("the user resuming") { (try? store.settings().isPaused) == false }
            try await ReadingChecks.settle(app.slowUntil.timeIntervalSinceNow + 0.5)
        }
        try check(app.texts.isEmpty && app.files.isEmpty && model.historyEntries.isEmpty,
                  "Nor one that the app hands over only after the user has resumed in the other running copy")
        app.slowUntil = .now + 0.5
        try copyCaptionedPicture(3)
        try await waitUntil("a text and a picture") { !app.texts.isEmpty && model.historyEntries.count == 1 }
        try check(model.historyEntries[0].date > app.arrival, "A slow copy from after it is saved, its picture above its text in the list")
        await model.finishHistory()
    }

    private static func checkUnreadableFiles(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let history = directory.appending(path: "history")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let damaged = directory.appending(path: "Paper birds.png"), large = directory.appending(path: "Poster.tiff")
        let good = directory.appending(path: "Harbour.png")
        try Data("damaged".utf8).write(to: damaged)
        try Data().write(to: large)
        // Over 128 MB, without taking up that much of the disk.
        try FileHandle(forWritingTo: large).truncate(atOffset: 129 * 1024 * 1024)
        try ReadingStage.picture(number: 1).write(to: good)

        board.clearContents()
        board.writeObjects([damaged as NSURL])
        let app = Connection()
        let model = try await app.launch(history, board)
        try check(app.files.isEmpty && model.historyEntries.isEmpty, "A picture file that can't be read is left out if it was copied before the launch")
        board.clearContents()
        board.writeObjects([damaged, large, good] as [NSURL])
        try await waitUntil("two files and a picture") { app.files.count == 2 && model.historyEntries.count == 1 }
        try check(Set(app.files) == ["Paper birds.png", "Poster.tiff"] && app.sources == ["com.apple.finder", "com.apple.finder"] &&
                  model.historyEntries[0].source == "com.apple.finder",
                  "Copied later it is kept as a file, as is one that is too large, while the others of the same copy become pictures")
        await model.finishHistory()

        try FileManager.default.removeItem(at: good)
        let next = Connection()
        let restarted = try await next.launch(history, board)
        try check(next.files.isEmpty && restarted.historyEntries.count == 1,
                  "None of them comes back as a file at the next launch, also not a picture whose file has been deleted since")

        /// The main thread gets to the file only after the picture has been deleted.
        func beBusy() { Thread.sleep(forTimeInterval: 0.3) }
        board.clearContents()
        board.writeObjects([damaged as NSURL])
        let deletion = Task.immediate { await restarted.removeImages([restarted.historyEntries[0].id]) }
        beBusy()
        await deletion.value
        try await ReadingChecks.settle(0.3)
        try check(next.files == ["Paper birds.png"] && restarted.historyEntries.isEmpty,
                  "A copied picture file that can't be read is also kept when a picture is deleted right after")
        await restarted.finishHistory()
    }
}
