import AppKit
import SwiftUI

/// Copied texts, links, colours and files: what is taken from the clipboard, how it is kept, and how it goes back.
@MainActor
enum ClipChecks {
    static func run(directory: URL) async throws {
        try checkLinks()
        try checkColors()
        try checkImport()
        try checkSlowApps()
        try checkPrivateCopies()
        try checkLeftOutOfHistories()
        try checkPictures(directory: directory.appending(path: "pictures"))
        try await checkRoundTrip(directory: directory.appending(path: "round-trip"))
        try checkRepeatedCopies(directory: directory.appending(path: "repeated"))
        try checkLimits(directory: directory.appending(path: "limits"))
        try checkUnpinning(directory: directory.appending(path: "unpinning"))
        try checkClockSetBack(directory: directory.appending(path: "clock"))
        try checkDamage(directory: directory.appending(path: "damage"))
        try checkUnreadableFiles(directory: directory.appending(path: "unreadable"))
        try checkSizes(directory: directory.appending(path: "sizes"))
        try await checkDamagedRows(directory: directory.appending(path: "rows"))
        try checkLaterVersion(directory: directory.appending(path: "later"))
        try await checkSharedFolder(directory: directory.appending(path: "shared"))
        try await checkRememberedList(directory: directory.appending(path: "remembered"))
        try await checkSearch(directory: directory.appending(path: "search"))
        try await checkManyAccents(directory: directory.appending(path: "accents"))
        try await checkLargeText(directory: directory.appending(path: "large"))
        try await checkFiles(directory: directory.appending(path: "files"))
        try await checkSeveralFiles(directory: directory.appending(path: "several"))
        try await checkSlowDisk(directory: directory.appending(path: "slow-disk"))
        try await checkFolders(directory: directory.appending(path: "folders"))
        try await checkPipes(directory: directory.appending(path: "pipes"))
        try await checkBookmarks(directory: directory.appending(path: "bookmarks"))
        try await checkFileNotAnswering(directory: directory.appending(path: "not-answering"))
        try checkQuitAfterCopy(directory: directory.appending(path: "quit"))
        try await checkQuickCopies(directory: directory.appending(path: "quick"))
    }

    // MARK: Links and colours

    /// The entries of a table that went wrong.
    private static func listed(_ wrong: [String]) -> String { wrong.isEmpty ? "" : ", but not \(wrong)" }

    private static func checkLinks() throws {
        let links = [
            "https://harbourferries.example/bookings?from=old-quay&to=skerry-island#times": nil,
            "  https://inkpluck.app\n": "https://inkpluck.app",
            "HTTPS://INKPLUCK.APP": nil,
            "http://localhost:3000/status": nil,
            "https://en.wikipedia.org/wiki/Ferry_(boat)": nil,
            "inkpluck.app": "https://inkpluck.app",
            "Inkpluck.app/help": "https://Inkpluck.app/help",
            "www.harbourferries.com": "https://www.harbourferries.com",
            "harbourferries.co.uk": "https://harbourferries.co.uk",
            "harbourferries.com:8080": "https://harbourferries.com:8080",
            "docs.rs/serde/latest": "https://docs.rs/serde/latest"
        ]
        let wrongLinks = links.filter { ClipKind.webAddress($0.key)?.absoluteString != $0.value ?? $0.key }.keys
        try check(wrongLinks.isEmpty, "Whole addresses are links, and bare ones get https" + listed(wrongLinks.sorted()))

        let texts = [
            "", "main.rs", "README.md", "install.sh", "setup.py", "photos.zip", "ferry.mov", "logo.ai", "src/main.rs", "node.js", "index.html",
            "com", "app", ".com", "e.g.", "3.5", "1.2.3", "and/or", "192.168.1.1", "foo,bar.com", "maya@inkpluck.app", "mailto:maya@inkpluck.app",
            "https://maya:secret@inkpluck.app", "https://maya@inkpluck.app", "ftp://inkpluck.app", "file:///etc/hosts", "javascript:alert(1)",
            "https://", "See https://inkpluck.app", "https://inkpluck.app is here", "https://inkpluck.app\nhttps://inkpluck.app/help",
            "inkpluck.app and harbourferries.com", "https://inkpluck.app/" + String(repeating: "a", count: 9000)
        ]
        let wrongTexts = texts.filter { ClipKind.kind(of: $0) != .text }
        try check(wrongTexts.isEmpty, "File names, mail addresses, addresses with a password and sentences stay text" + listed(wrongTexts))
    }

    private static func checkColors() throws {
        func color(_ text: String) -> [Int]? {
            ClipKind.color(text).map { [$0.red, $0.green, $0.blue, $0.opacity].map { Int(($0 * 255).rounded()) } }
        }
        let colors = [
            "#0A2EC4": [10, 46, 196, 255], " #f97c10\n": [249, 124, 16, 255], "#fa0": [255, 170, 0, 255], "#fa08": [255, 170, 0, 136],
            "#0A2EC480": [10, 46, 196, 128], "rgb(10, 46, 196)": [10, 46, 196, 255], "rgba(10,46,196,0.5)": [10, 46, 196, 128],
            "RGB(10 46 196 / 50%)": [10, 46, 196, 128], "rgb(100%, 0%, 50%)": [255, 0, 128, 255], "rgb(300, -20, 0)": [255, 0, 0, 255],
            "hsl(0, 100%, 50%)": [255, 0, 0, 255], "hsl(120deg 100% 25%)": [0, 128, 0, 255], "hsla(-120, 100%, 50%, .5)": [0, 0, 255, 128],
            "hsl(210, 0%, 50%)": [128, 128, 128, 255]
        ]
        let wrong = colors.filter { color($0.key) != $0.value || ClipKind.kind(of: $0.key) != .color }.keys
        try check(wrong.isEmpty, "Colours in hex, rgb and hsl are read" + listed(wrong.sorted()))
        let texts = ["#", "#12", "#12345", "#1234567", "#ggg", "0A2EC4", "#0A2EC4 #F97C10", "colour: #0A2EC4", "#０A２EC４", "rgb(1, 2)",
                     "rgb(1 2 3 4)", "rgb(a, b, c)", "rgb(1.2.3, 4, 5)", "rgb(1, 2, 3", "hsl(50%, 10%, 10%)", "hsv(1, 2, 3)"]
        let taken = texts.filter { ClipKind.color($0) != nil }
        try check(taken.isEmpty, "Anything else isn't a colour" + listed(taken))
    }

    // MARK: The clipboard

    private static func withBoard<T>(_ body: (NSPasteboard) throws -> T) rethrows -> T {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        return try body(board)
    }

    private static func item(_ values: [NSPasteboard.PasteboardType: Data]) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: type) }
        return item
    }

    private static func put(_ items: [any NSPasteboardWriting], on board: NSPasteboard) throws {
        board.clearContents()
        guard board.writeObjects(items) else { throw CheckFailure("Could not prepare the clipboard.") }
    }

    private static func capture(_ items: [any NSPasteboardWriting]) throws -> ClipCapture? {
        try withBoard { board in
            try put(items, on: board)
            return ClipImport.capture(from: board)
        }
    }

    private static func checkImport() throws {
        let rtf = Data(#"{\rtf1 Harbour \b Ferries}"#.utf8), html = Data("Harbour <b>Ferries</b>".utf8)
        guard case .text("Harbour Ferries", rtf, html)? = try capture([item([.string: Data("Harbour Ferries".utf8), .rtf: rtf, .html: html])])
        else { throw CheckFailure("A copied text is read with its RTF and HTML.") }
        try check(true, "A copied text is read with its RTF and HTML")
        for blank in ["", " \n\t ", "\u{0}"] {
            try check(try capture([item([.string: Data(blank.utf8), .html: html])]) == nil, "A copy of \(blank.debugDescription) is ignored")
        }
        guard case .text("Old Quay\nSkerry Island", nil, nil)? = try capture([
            item([.string: Data("Old Quay".utf8), .rtf: rtf]), item([.html: html]), item([.string: Data("Skerry Island".utf8)])
        ]) else { throw CheckFailure("Several copied texts become one, a line each, without the formatting of only one of them.") }
        try check(true, "Several copied texts become one, a line each, without the formatting of only one of them")

        let limit = 10 * 1024 * 1024
        guard case .text(let longest, _, _)? = try capture([item([.string: Data(repeating: 65, count: limit)])]) else {
            throw CheckFailure("A text of 10 MB is read.")
        }
        try check(longest.utf8.count == limit, "A text of 10 MB is read")
        try check(try capture([item([.string: Data(repeating: 65, count: limit + 1)])]) == nil, "A longer text is ignored")
        let app = BusyApp(delay: 0), rest = NSPasteboardItem(), half = item([.string: Data(repeating: 65, count: limit / 2)])
        rest.setDataProvider(app, forTypes: [.string])
        let long = try capture([half, item([.string: Data(repeating: 65, count: limit / 2)]), rest])
        try check(long == nil && app.asked.isEmpty, "Once several texts are too long together, the others aren't read")
        guard case .text("Harbour", nil, html)? = try capture([
            item([.string: Data("Harbour".utf8), .rtf: Data(repeating: 65, count: 4 * 1024 * 1024 + 1), .html: html])
        ]) else { throw CheckFailure("Formatting over 4 MB is left out and the text is kept.") }
        try check(true, "Formatting over 4 MB is left out and the text is kept")

        guard let address = URL(string: "https://harbourferries.example/bookings"),
              case .text("https://harbourferries.example/bookings", nil, nil)? = try capture([address as NSURL]) else {
            throw CheckFailure("A link copied without a text is kept as its address.")
        }
        try check(true, "A link copied without a text is kept as its address")
    }

    /// Produces a text and its formatting when asked for them, each after a while.
    private final class BusyApp: NSObject, NSPasteboardItemDataProvider {
        private let delay: TimeInterval
        private(set) var asked: [NSPasteboard.PasteboardType] = []

        init(delay: TimeInterval) { self.delay = delay }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            asked.append(type)
            Thread.sleep(forTimeInterval: delay)
            item.setData(Data("Harbour Ferries".utf8), forType: type)
        }
    }

    private static func checkSlowApps() throws {
        func copied(after delay: TimeInterval) throws -> (hasFormatting: Bool, asked: [NSPasteboard.PasteboardType]) {
            let app = BusyApp(delay: delay), item = NSPasteboardItem()
            item.setDataProvider(app, forTypes: [.string, .rtf, .html])
            guard case .text("Harbour Ferries", let rtf, let html)? = try capture([item]) else { throw CheckFailure("No text.") }
            return (rtf != nil && html != nil, app.asked)
        }
        let quick = try copied(after: 0.1), slow = try copied(after: 0.6)
        try check(quick.hasFormatting && quick.asked == [.string, .rtf, .html],
                  "An app that produces a copy when asked is asked for its formatting too")
        try check(!slow.hasFormatting && slow.asked == [.string],
                  "One that takes over half a second for the text isn't asked for more, and the text is kept without formatting")
        let app = BusyApp(delay: 0.6), item = item([.string: Data("Harbour Ferries".utf8)])
        item.setDataProvider(app, forTypes: [.rtf, .html])
        guard case .text("Harbour Ferries", .some, nil)? = try capture([item]), app.asked == [.rtf] else {
            throw CheckFailure("One that takes that long for its RTF isn't asked for HTML.")
        }
        try check(true, "One that takes that long for its RTF isn't asked for HTML")
    }

    /// Provides a text when asked, and marks the copy as concealed only then.
    private final class LateMark: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            pasteboard?.addTypes([concealed], owner: nil)
            pasteboard?.setData(Data(), forType: concealed)
            item.setString("secret", forType: type)
        }
    }

    private static func checkPrivateCopies() throws {
        let text = Data("secret".utf8)
        for name in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
                     "com.agilebits.onepassword", "net.antelle.keeweb", "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping"] {
            let mark = NSPasteboard.PasteboardType(name)
            let alone = try capture([item([.string: text, mark: Data()])])
            let onAnother = try capture([item([.string: text]), item([mark: Data()])])
            try check(alone == nil && onAnother == nil, "A copy marked \(name) is ignored, also when another of its items has the mark")
        }
        let provider = LateMark()
        let promised = NSPasteboardItem()
        promised.setDataProvider(provider, forTypes: [.string])
        let late = try withExtendedLifetime(provider) { try capture([promised]) }
        try check(late == nil, "A copy marked as private while its text is read is ignored")
        try check(try capture([URL(filePath: "/tmp/Studio lease.pdf") as NSURL, item([.init("org.nspasteboard.ConcealedType"): Data()])]) == nil,
                  "Copied files with a private mark are ignored")
    }

    /// Passwords copies with a method of macOS's own, which marks a password to be left out of histories and adds no type.
    private static func checkLeftOutOfHistories() throws {
        let services = "/System/Library/Frameworks/AuthenticationServices.framework/Versions/A/AuthenticationServices"
        let write = NSSelectorFromString("as_writeString:isSensitive:"), expire = NSSelectorFromString("_setExpirationDate:")
        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let png = pixels.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not draw a picture.") }
        try withBoard { board in
            guard dlopen(services, RTLD_LAZY) != nil, board.responds(to: write), board.responds(to: expire),
                  let writing = board.method(for: write), let expiring = board.method(for: expire) else {
                throw CheckFailure("This macOS no longer has the method that Passwords copies with.")
            }
            let copy = unsafeBitCast(writing, to: (@convention(c) (NSPasteboard, Selector, NSString, Bool) -> Void).self)
            copy(board, write, "correct horse battery staple", true)
            try check(ClipImport.capture(from: board) == nil, "A password that Passwords copies is ignored, as macOS marks it to be left out")
            copy(board, write, "maya.lindqvist", false)
            guard case .text("maya.lindqvist", _, _)? = ClipImport.capture(from: board) else {
                throw CheckFailure("A user name that Passwords copies without that mark is kept.")
            }
            try check(true, "A user name that Passwords copies without that mark is kept")
            try put([item([.string: Data("Harbour Ferries".utf8)])], on: board)
            guard case .text("Harbour Ferries", _, _)? = ClipImport.capture(from: board) else {
                throw CheckFailure("An ordinary text copied next is kept.")
            }
            try check(true, "An ordinary text copied next is kept")

            let mark = unsafeBitCast(expiring, to: (@convention(c) (NSPasteboard, Selector, NSDate) -> Bool).self)
            board.clearContents()
            guard mark(board, expire, Date(timeIntervalSinceNow: 60) as NSDate), board.setData(png, forType: .png) else {
                throw CheckFailure("Could not mark a picture.")
            }
            try check(ImageImport.historyInputs(from: board, limit: 5).inputs.isEmpty, "A picture that macOS marks the same way is ignored too")
        }
    }

    private static func checkPictures(directory: URL) throws {
        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let png = pixels.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not draw a picture.") }
        let html = Data(#"<img src="https://harbourferries.example/poster">"#.utf8)
        try check(try capture([item([.png: png, .html: html])]) == nil, "A picture copied in Chrome doesn't also become a text")
        for text in ["https://harbourferries.example/poster", "http://inkpluck.app/a.png\n", "data:image/png;base64,iVBORw0K", "Paper birds.png",
                     "poster.JPG"] {
            try check(try capture([item([.png: png, .string: Data(text.utf8)])]) == nil, "A copied picture's \(text.debugDescription) is ignored")
        }
        try check(try capture([item([.png: png, .URL: Data("https://harbourferries.example/poster".utf8)])]) == nil,
                  "So is its address when that comes without a text")
        guard case .text("Old Quay\t08:15", _, _)? = try capture([item([.png: png, .string: Data("Old Quay\t08:15".utf8)])]),
              case .text("https://harbourferries.example/poster", _, _)? =
                try capture([item([.string: Data("https://harbourferries.example/poster".utf8)])]) else {
            throw CheckFailure("A real text beside a picture is kept, and so is a picture's address without the picture.")
        }
        try check(true, "A real text beside a picture is kept, and so is a picture's address without the picture")
        try withBoard { board in
            let office = NSPasteboard.PasteboardType("com.microsoft.ObjectLink")
            @MainActor func pictures() -> Int { ImageImport.historyInputs(from: board, limit: 5).inputs.count }
            try put([item([office: Data([1]), .png: png, .string: Data("Old Quay\t08:15".utf8)])], on: board)
            try check(pictures() == 0, "Cells copied in Excel don't also become a picture")
            try put([item([office: Data([1]), .png: png])], on: board)
            try check(pictures() == 1, "A picture copied in PowerPoint is a picture")
            var counts: [Int] = []
            for format in ["com.microsoft.bmp", "com.microsoft.ico"] {
                try put([item([.png: png, .init(format): png, .string: Data("Figure 3: revenue".utf8)])], on: board)
                counts.append(pictures())
            }
            try check(counts == [1, 1], "A picture copied with a caption is a picture, also when the copy offers it as BMP or ICO")
            try put([item([.png: png, .string: Data("\u{FFFC}".utf8)])], on: board)
            try check(pictures() == 1 && ClipImport.capture(from: board) == nil, "The character that stands for a picture isn't a text")
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let photo = directory.appending(path: "Paper birds.png"), lease = directory.appending(path: "Studio lease.pdf")
        try png.write(to: photo)
        try Data("%PDF".utf8).write(to: lease)
        try check(try capture([photo as NSURL]) == nil, "A picture copied as a file becomes a picture only")
        let mixed = try capture([photo as NSURL, lease as NSURL, directory as NSURL])
        guard case .files(let urls)? = mixed else { throw CheckFailure("Other files beside a picture are kept.") }
        try check(urls.map(\.lastPathComponent) == ["Studio lease.pdf", "pictures"], "From a mixed copy only the files that aren't pictures are kept")
        let app = BusyApp(delay: 0), drawing = NSPasteboardItem()
        drawing.setDataProvider(app, forTypes: [.png])
        guard case .files([lease])? = try capture([lease as NSURL, drawing]) else { throw CheckFailure("A file beside a picture is kept.") }
        try check(app.asked.isEmpty, "Looking for files doesn't read the pictures beside them")
        let named = item([.string: Data("Studio lease.pdf".utf8), .fileURL: lease.dataRepresentation, .tiff: png])
        guard case .files(let one)? = try capture([named]) else { throw CheckFailure("A file copied in Finder is a file.") }
        try check(one.map(\.lastPathComponent) == ["Studio lease.pdf"], "A file copied in Finder with its name and icon is a file")
    }

    // MARK: Keeping

    private static func history(_ directory: URL) -> ClipHistory {
        let history = ClipHistory(store: ClipStore(directory: directory))
        history.start()
        return history
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    private static func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private static func names(in directory: URL, prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }.sorted()
    }

    private static func checkRoundTrip(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let first = history(directory)
        try check(first.isReady && first.clips.isEmpty && first.notice == nil, "A new history is empty and ready")
        let text = "\n  Can we move\tThursday’s\r\nreview to 3:30? 👨‍👩‍👧\u{7}  \n" + String(repeating: "word ", count: 100)
        let rtf = Data(#"{\rtf1 Can we}"#.utf8), html = Data("<b>Can we</b>".utf8)
        first.add(.text(text, rtf: rtf, html: html), at: date(1), limit: 200)
        first.add(.text("inkpluck.app"), at: date(2), limit: 200)
        first.add(.text("#0A2EC4"), at: date(3), limit: 200)
        let pinned = first.clips[1].id
        first.setPin(-1.5, for: pinned)

        let second = history(directory)
        try check(second.clips == first.clips && second.usedBytes == first.usedBytes && second.usedBytes > 0,
                  "Texts, links, colours and pins are the same after a restart")
        try check(second.clips.map(\.kind) == [.color, .link, .text] && second.clips[1].pin == -1.5, "The newest copy comes first")
        let saved = second.clips[2]
        try check(saved.title.hasPrefix("Can we move Thursday’s review to 3:30? 👨‍👩‍👧 word word") && saved.title.count == 301 && saved.title.hasSuffix("…"),
                  "The title is the start of the text on one line, without control characters")
        try check(second.text(of: saved.id) == text, "The whole text is kept as it was copied")
        let read = (await second.loadText(of: saved.id), await second.loadText(of: pinned), await second.loadText(of: UUID()))
        try check(read.0 == text && read.1 == "inkpluck.app" && read.2 == nil,
                  "A search reads the same texts, and nothing for a clip that is gone")
        try check(try mode(directory) == 0o700 && names(in: directory, prefix: "").allSatisfy { try mode(directory.appending(path: $0)) == 0o600 },
                  "Only the user can read the folder and its files")

        var done = await second.copy(saved.id, plain: false, to: board)
        try check(done && board.string(forType: .string) == text && board.data(forType: .rtf) == rtf && board.data(forType: .html) == html,
                  "Copying a text gives back its formatting")
        done = await second.copy(saved.id, plain: true, to: board)
        try check(done && board.string(forType: .string) == text && board.types?.contains(.rtf) == false && board.types?.contains(.html) == false,
                  "Copy as Plain Text gives back the text alone")
        done = await second.copy(pinned, plain: false, to: board)
        try check(done && board.string(forType: .string) == "inkpluck.app" && board.string(forType: .URL) == "https://inkpluck.app",
                  "Copying a link gives back the text and its address")
        done = await second.copy(UUID(), plain: false, to: board)
        try check(!done && board.string(forType: .string) == "inkpluck.app", "A clip that is gone leaves the clipboard alone")

        second.edit(saved.id, text: "#F97C10")
        let third = history(directory)
        let edited = third.clips[2]
        try check(edited.id == saved.id && edited.kind == .color && edited.title == "#F97C10" && edited.date == saved.date &&
                  third.text(of: saved.id) == "#F97C10" && third.pasteboardItem(for: saved.id, plain: false)?.types == [.string],
                  "An edited text keeps its place and loses its formatting")
        third.edit(saved.id, text: " \n")
        try check(third.text(of: saved.id) == "#F97C10", "A text can't be edited to nothing")
        third.remove([saved.id, pinned])
        try check(third.clips.count == 1 && history(directory).clips == third.clips && third.text(of: saved.id) == nil &&
                  names(in: directory, prefix: "clip-").count == 1, "Deleted clips are gone from the disk too")
    }

    private static func checkRepeatedCopies(directory: URL) throws {
        let clips = history(directory)
        let rtf = Data("{\\rtf1 A}".utf8), newer = Data("{\\rtf1 B}".utf8)
        clips.add(.text("Booking reference QK7F 2291", rtf: rtf), at: date(1), limit: 200)
        let id = clips.clips[0].id
        clips.setPin(2, for: id)
        clips.add(.text("Old Quay"), at: date(2), limit: 200)
        clips.add(.text("Booking reference QK7F 2291"), at: date(3), limit: 200)
        let store = ClipStore(directory: directory)
        try check(clips.clips.count == 2 && clips.clips[0].id == id && clips.clips[0].pin == 2 && clips.clips[0].date == date(3) &&
                  store.contents(of: id).rtf == rtf,
                  "The same text copied again moves up and keeps its pin and formatting, as after Copy as Plain Text")
        clips.add(.text("Booking reference QK7F 2291", rtf: newer), at: date(4), limit: 200)
        try check(store.contents(of: id).rtf == newer && clips.clips.count == 2, "It takes the formatting of the newer copy")
        func source() -> CopySource? { history(directory).clips.first { $0.id == id }?.source }
        try check(source() == nil, "A clip without a source has none")
        clips.add(.text("Booking reference QK7F 2291"), from: "com.apple.Safari", at: date(4.2), limit: 200)
        try check(source() == "com.apple.Safari", "Where a text was copied is saved with it")
        clips.add(.text("Booking reference QK7F 2291"), from: .inkpluck, at: date(4.4), limit: 200)
        clips.edit(id, text: "Booking reference QK7F 2292")
        clips.edit(id, text: "Booking reference QK7F 2291")
        try check(source() == "com.apple.Safari" && clips.clips[0].id == id, "Copying it from Inkpluck's list or editing it doesn't change that")
        clips.add(.text("Booking reference QK7F 2291", rtf: newer), from: .otherDevice, at: date(4.6), limit: 200)
        try check(source() == .otherDevice, "Copying it somewhere else does")
        clips.add(.text("booking reference QK7F 2291"), at: date(5), limit: 200)
        try check(clips.clips.count == 3 && clips.clips[0].id != id, "A text that differs is another clip")
        try Data("{".utf8).write(to: directory.appending(path: "clip-\(id.uuidString).json"))
        try check(clips.text(of: id) == nil && clips.text(of: clips.clips[0].id) != nil, "A damaged clip loses only its own text")
        clips.add(.text("Booking reference QK7F 2291"), at: date(6), limit: 200)
        try check(clips.clips[0].id == id && clips.clips[0].pin == 2 && clips.text(of: id) == "Booking reference QK7F 2291",
                  "Copying the text again repairs it")

        let edits = directory.appending(path: "edits"), piers = history(edits)
        for number in 4...6 { piers.add(.text("Pier \(number)"), at: date(Double(number)), limit: 200) }
        piers.add(.files([URL(filePath: "/Harbour/Rota.txt"), URL(filePath: "/Harbour/Studio lease.pdf")]), at: date(7), limit: 200)
        let six = piers.clips[1].id, five = piers.clips[2].id
        piers.edit(five, text: "Pier 4")
        try check(piers.clips.map(\.title) == ["Rota.txt and 1 more", "Pier 6", "Pier 4"] && piers.clips[2].id == five &&
                  history(edits).clips.count == 3 && names(in: edits, prefix: "clip-").count == 3,
                  "A text edited to say the same as another one replaces it, on disk too")
        piers.setPin(0, for: five)
        piers.edit(six, text: "Pier 4")
        try check(piers.clips.filter { $0.title == "Pier 4" }.map(\.id) == [six, five], "A pinned one stays beside it")
    }

    private static func checkLimits(directory: URL) throws {
        let clips = history(directory)
        for number in 1...5 { clips.add(.text("Crossing \(number)"), at: date(Double(number)), limit: 5) }
        clips.setPin(0, for: clips.clips[4].id)
        func titles() -> [String] { clips.clips.map { String($0.title.suffix(1)) } }
        clips.add(.text("Crossing 6"), at: date(6), limit: 5)
        try check(titles() == ["6", "5", "4", "3", "2", "1"], "A pinned clip doesn't count towards the limit")
        clips.add(.text("Crossing 7"), at: date(7), limit: 5)
        try check(titles() == ["7", "6", "5", "4", "3", "1"], "Beyond the limit the oldest clip that isn't pinned goes")
        clips.trim(to: 2)
        try check(titles() == ["7", "6", "1"] && history(directory).clips == clips.clips && names(in: directory, prefix: "clip-").count == 3,
                  "A lower limit applies at once, also on disk, and pinned clips stay")

        // A lower limit can also come from elsewhere: from another running copy, or from lost preferences, which start at 200.
        let lower = directory.appending(path: "lower"), piers = history(lower)
        for number in 1...4 { piers.add(.text("Pier \(number)"), at: date(Double(number)), limit: 4) }
        piers.add(.text("Pier 5"), at: date(5), limit: 2)
        piers.add(.text("Pier 3"), at: date(6), limit: 2)
        try check(piers.clips.map(\.title) == ["Pier 3", "Pier 5", "Pier 4", "Pier 2"] && names(in: lower, prefix: "clip-").count == 4,
                  "A copy takes no more texts than it adds, also under a lower limit from elsewhere. Only Settings takes more, after asking")

        // The app's limit is at least 1, and a new copy counts first, so only a limit of 0 can cut it at once.
        let none = directory.appending(path: "none"), nothing = history(none)
        nothing.add(.text("Gate code 4471"), at: date(1), limit: 0)
        try check(nothing.clips.isEmpty && nothing.notice == nil && names(in: none, prefix: "clip-").isEmpty,
                  "A copy that the limit cuts at once leaves no file behind")
    }

    /// A copy removes no more texts than it adds, so a text unpinned in a full list would leave one too many for good.
    private static func checkUnpinning(directory: URL) throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let clips = history(directory), preferences = Preferences(defaults: MemoryDefaults())
        let model = ClipboardModel(reader: PanelModel(pasteboard: board), clips: clips, preferences: preferences, pasteboard: board)
        func add(_ number: Int) { clips.add(.text("Ferry \(number)"), at: date(Double(number)), limit: preferences.textLimit) }
        func toggle(_ number: Int) { if let id = clips.clips.first(where: { $0.title == "Ferry \(number)" })?.id { model.togglePin(id) } }
        func numbers() -> [String] { clips.clips.map { String($0.title.dropFirst("Ferry ".count)) } }
        preferences.textLimit = 3
        for number in 1...3 { add(number) }
        toggle(3)
        add(4)
        toggle(3)
        try check(numbers() == ["4", "3", "2"] && names(in: directory, prefix: "clip-").count == 3,
                  "Unpinning a text in a full list removes the oldest one that isn't pinned at once")
        for number in 5...14 { add(number) }
        try check(numbers() == ["14", "13", "12"], "After that the list keeps to its limit")

        // A lower limit from elsewhere, such as another running copy, is applied only once Settings has asked.
        preferences.textLimit = 1
        toggle(14)
        toggle(14)
        try check(numbers() == ["14", "13", "12"], "An unpin in a list over its limit by more than one removes nothing")

        preferences.textLimit = 3
        if let oldest = clips.clips.last?.id { model.edit(oldest) }
        toggle(14)
        add(15)
        toggle(14)
        model.cancelEditing()
        try check(numbers() == ["15", "14", "12"], "The text that is being edited stays, and the next oldest goes instead")
    }

    /// Texts saved before the clock was set back carry later dates than the clock shows now.
    private static func checkClockSetBack(directory: URL) throws {
        let clips = history(directory), ahead = Date.now + 24 * 3_600
        for number in 1...3 { clips.add(.text("Ahead \(number)"), at: ahead + Double(number), limit: 3) }
        clips.add(.text("Copied now"), at: .now, limit: 3)
        try check(clips.clips.map(\.title) == ["Copied now", "Ahead 3", "Ahead 2"] && clips.clips[0].date > ahead + 3 &&
                  names(in: directory, prefix: "clip-").count == 3,
                  "After the clock was set back, a new copy is saved at the top of a full list, just after the later dates")
        clips.add(.text("Ahead 2"), at: .now, limit: 3)
        clips.add(.text("Copied later"), at: .now, limit: 3)
        try check(clips.clips.map(\.title) == ["Copied later", "Ahead 2", "Copied now"],
                  "A text copied again goes to the top too, so the next copy doesn't push it out")

        let end = history(directory.appending(path: "end"))
        end.add(.text("At the end of time"), at: Date(timeIntervalSinceReferenceDate: .greatestFiniteMagnitude), limit: 1)
        end.add(.text("Copied now"), at: .now, limit: 1)
        try check(end.clips.map(\.title) == ["Copied now"] && end.notice == nil,
                  "No date comes after the largest one a file can hold, and still the limit never cuts the copy just made")
    }

    private static func checkDamage(directory: URL) throws {
        let clips = history(directory)
        for number in 1...4 { clips.add(.text("Crossing \(number)", html: Data("<i>".utf8)), at: date(Double(number)), limit: 200) }
        clips.setPin(3, for: clips.clips[3].id)
        let before = clips.clips
        let index = directory.appending(path: "index.json")
        func file(_ clip: Clip) -> URL { directory.appending(path: "clip-\(clip.id.uuidString).json") }

        try Data("{\"rows\":[{".utf8).write(to: index)
        try check(history(directory).clips == before, "A damaged index is rebuilt with every date and pin")
        clips.setPin(3, for: clips.clips[3].id)
        try check(try names(in: directory, prefix: "index").count == 1 && history(directory).clips == before,
                  "The next change replaces the damaged index, whose titles would otherwise stay after clearing")
        try FileManager.default.removeItem(at: index)
        clips.add(.text("Crossing 5"), at: date(5), limit: 200)
        try check(Array(clips.clips.dropFirst()) == before, "An index that is lost while Inkpluck runs is rebuilt too")

        try Data("damaged".utf8).write(to: index)
        try Data("damaged".utf8).write(to: file(before[1]))
        let rebuilt = history(directory)
        try check(rebuilt.clips == clips.clips.filter { $0.id != before[1].id } && rebuilt.notice == nil &&
                  (try? Data(contentsOf: file(before[1]))) == Data("damaged".utf8),
                  "With a damaged clip beside it, only that clip is lost, and its file stays")
        try FileManager.default.removeItem(at: file(before[1]))

        // What a crash leaves behind: a clip that never reached the index, and half-written files.
        let leftover = directory.appending(path: "clip-\(UUID().uuidString).json")
        try Data(contentsOf: file(before[0])).write(to: leftover)
        try Data("{".utf8).write(to: directory.appending(path: "index.json.new"))
        try Data("{".utf8).write(to: directory.appending(path: file(before[0]).lastPathComponent + ".new"))
        try FileManager.default.removeItem(at: file(before[2]))
        let swept = history(directory)
        try check(swept.clips == rebuilt.clips.filter { $0.id != before[2].id }, "A row whose file is gone goes too")
        try check(try names(in: directory, prefix: "clip-").count == swept.clips.count && names(in: directory, prefix: "index").count == 1,
                  "Leftovers of an interrupted save are removed")

        // The index can't be replaced, as on a full disk.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
        swept.edit(before[0].id, text: "Crossing 8")
        let edited = swept.notice
        swept.add(.text("Crossing 7"), at: date(7), limit: 200)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
        try check(edited?.hasPrefix("Couldn’t save the text.") == true && swept.text(of: before[0].id) == before[0].title &&
                  history(directory).clips == swept.clips, "After an edit that can't be saved, the clip still holds what its row shows")
        try check(swept.notice?.hasPrefix("Couldn’t save what you copied.") == true &&
                  names(in: directory, prefix: "index") == ["index.json"],
                  "A save that fails leaves no half-written file behind")
        try check(try names(in: directory, prefix: "clip-").count == swept.clips.count, "Nor the text, which no row would show")

        let locked = file(before[0])
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        swept.removeAll()
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        try check(swept.notice?.hasPrefix("Couldn’t delete the items.") == true && history(directory).clips == swept.clips && !swept.clips.isEmpty,
                  "Clips whose file is locked aren't deleted, and the list says so")
        swept.remove([before[0].id])
        try check(swept.notice == nil && !FileManager.default.fileExists(atPath: locked.path), "Once unlocked they can be")

        let blocked = directory.appending(path: "blocked")
        try Data().write(to: blocked)
        let failing = history(blocked)
        failing.add(.text("Crossing 6"), at: date(6), limit: 200)
        try check(failing.clips.isEmpty && failing.notice?.hasPrefix("Couldn’t save what you copied.") == true, "A copy that can't be saved says so")
    }

    /// A lost index, beside a clip's file that can't be read at all and a folder named like a clip's file.
    private static func checkUnreadableFiles(directory: URL) throws {
        let clips = history(directory), files = FileManager.default
        for number in 1...3 { clips.add(.text("Crossing \(number)"), at: date(Double(number)), limit: 200) }
        let before = clips.clips
        let locked = directory.appending(path: "clip-\(before[1].id.uuidString).json"), folder = directory.appending(path: "clip-folder.json")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        try files.removeItem(at: directory.appending(path: "index.json"))
        let rebuilt = history(directory)
        try check(rebuilt.clips == before.filter { $0.id != before[1].id } && rebuilt.notice == nil && rebuilt.hasUnreadable,
                  "When the index is lost, a clip whose file can't be read loses only that clip, also beside a folder named like a clip")
        rebuilt.add(.text("Crossing 4"), at: date(4), limit: 200)
        try check(rebuilt.notice == nil && rebuilt.clips.map(\.title) == ["Crossing 4", "Crossing 3", "Crossing 1"], "New copies are saved all the same")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        let readable = history(directory)
        try check(readable.clips == [rebuilt.clips[0]] + before && readable.text(of: before[1].id) == "Crossing 2" &&
                  files.fileExists(atPath: folder.path), "Once its file can be read again, the clip is back in its place, and the folder stays")
    }

    /// Sizes that only an index changed by hand can hold.
    private static func checkSizes(directory: URL) throws {
        let clips = history(directory)
        for number in 1...3 { clips.add(.text("Crossing \(number)"), at: date(Double(number)), limit: 200) }
        let saved = try rows(in: directory)
        func launch(sizes: [Int64]) throws -> ClipHistory {
            try save(zip(saved, sizes).map { row, size in row.merging(["storedBytes": size]) { $1 } }, in: directory)
            return history(directory)
        }
        let huge = try launch(sizes: [.max, 100, 10])
        try check(huge.clips == clips.clips && huge.notice == nil && huge.usedBytes == .max,
                  "A size near the largest number doesn't stop a launch, and the total stops at the largest number")
        let negative = try launch(sizes: [.min, 100, 10])
        try check(negative.clips == clips.clips && negative.notice == nil && negative.usedBytes == 110, "A size below 0 counts as nothing")
    }

    private static func json(_ url: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    }

    private static func rows(in folder: URL) throws -> [[String: Any]] {
        try json(folder.appending(path: "index.json"))["rows"] as? [[String: Any]] ?? []
    }

    private static func save(_ rows: [[String: Any]], in folder: URL) throws {
        try JSONSerialization.data(withJSONObject: ["rows": rows]).write(to: folder.appending(path: "index.json"))
    }

    /// A row, or a clip's file, with another value in its clip.
    private static func changing(_ key: String, to value: Any?, in saved: [String: Any]) -> [String: Any] {
        var saved = saved, clip = saved["clip"] as? [String: Any] ?? [:]
        clip[key] = value
        saved["clip"] = clip
        return saved
    }

    /// The clips' own files are fine here, so no clip may go, whatever happened to the rows of the index.
    private static func checkDamagedRows(directory: URL) async throws {
        typealias Change = (inout [[String: Any]]) -> Void
        struct Folder { let url: URL, clips: [Clip], rows: [[String: Any]] }
        let texts = [3, 2, 1].map { "Crossing \($0)\nby boat" }
        /// Three clips, the middle one pinned, whose rows are then changed.
        func folder(_ name: String, _ change: Change) throws -> Folder {
            let url = directory.appending(path: name), clips = history(url)
            for (number, text) in texts.reversed().enumerated() { clips.add(.text(text), at: date(Double(number)), limit: 200) }
            clips.setPin(0, for: clips.clips[1].id)
            let saved = try rows(in: url)
            var changed = saved
            change(&changed)
            try save(changed, in: url)
            return Folder(url: url, clips: clips.clips, rows: saved)
        }
        /// Whether a launch finds every clip as it was, with its text, and leaves the index as it was too.
        func isWhole(_ folder: Folder) throws -> Bool {
            let now = history(folder.url)
            return try now.clips == folder.clips && now.notice == nil && now.clips.compactMap { now.text(of: $0.id) } == texts &&
                names(in: folder.url, prefix: "clip-").count == 3 && (rows(in: folder.url) as NSArray).isEqual(to: folder.rows)
        }
        let changes: [(String, Change)] = [
            ("a date that is a word", { $0[1] = changing("date", to: "yesterday", in: $0[1]) }),
            ("a kind that its file doesn't have", { $0[1] = changing("kind", to: "snippet", in: $0[1]) }),
            ("no title", { $0[1] = changing("title", to: nil, in: $0[1]) }),
            ("no size", { $0[1]["storedBytes"] = nil }),
            ("a damaged id", { $0[1] = changing("id", to: "G4D", in: $0[1]) }),
            ("another id", { $0[1] = changing("id", to: UUID().uuidString, in: $0[1]) }),
            ("no id", { $0[1] = changing("id", to: nil, in: $0[1]) }),
            ("nothing in it", { $0[1] = [:] }),
            ("a damaged row beside the good one", { $0.append(changing("date", to: "yesterday", in: $0[1])) }),
            ("two damaged rows", { $0[1]["storedBytes"] = nil; $0.append($0[1]) }),
            ("all sizes under another name", { for row in $0.indices { $0[row]["bytes"] = $0[row].removeValue(forKey: "storedBytes") } }),
            ("all rows in another shape", { $0 = $0.compactMap { $0["clip"] as? [String: Any] } })
        ]
        let folders = try changes.map { wrong, change in (wrong, try folder(UUID().uuidString, change)) }
        for launch in ["first", "next"] {
            let lost = try folders.filter { try !isWhole($1) }.map(\.0)
            try check(lost.isEmpty, "Whatever is wrong with a row, the \(launch) launch has its clip in its place, with its pin and its text" + listed(lost))
        }

        for (wrong, change) in changes where ["no size", "another id"].contains(wrong) {
            let stuck = try folder("stuck with \(wrong)", change), index = stuck.url.appending(path: "index.json")
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: index.path)
            let notice = history(stuck.url).notice
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: index.path)
            try check(notice?.hasPrefix("Couldn’t open the saved copies.") == true && isWhole(stuck),
                      "With \(wrong), a repair that can't be saved costs no text either, and the next launch makes it")
        }

        // A search reads the index on a thread with a small stack.
        for (kind, nest) in [("lists", { [$0] }), ("objects", { ["a": $0] })] as [(String, (Any) -> Any)] {
            let levels = (1...400).reduce(1 as Any) { level, _ in nest(level) }
            let nested = try folder(kind) { $0[1] = changing("date", to: levels, in: $0[1]) }
            let found = await ClipStore(directory: nested.url).matches("by boat")
            try check(found == Set(nested.clips.map(\.id)) && isWhole(nested), "400 \(kind) inside each other in a row don't crash a search")
        }
    }

    private static func checkLaterVersion(directory: URL) throws {
        let clips = history(directory)
        for number in 1...3 { clips.add(.text("Crossing \(number)"), at: date(Double(number)), limit: 200) }
        let later = clips.clips[1].id
        clips.setPin(0, for: later)
        let index = directory.appending(path: "index.json"), file = directory.appending(path: "clip-\(later.uuidString).json")
        let readable = try Data(contentsOf: file)
        let contents = try JSONSerialization.data(withJSONObject: changing("kind", to: "snippet", in: json(file)))
        func isLater(_ row: [String: Any]) -> Bool { (row["clip"] as? [String: Any])?["id"] as? String == later.uuidString }
        /// Saves the clip as a later version with a new kind of clip does.
        func makeSnippet() throws {
            try contents.write(to: file)
            try save(rows(in: directory).map { isLater($0) ? changing("kind", to: "snippet", in: $0) : $0 }, in: directory)
        }
        try makeSnippet()
        let row = try rows(in: directory).first(where: isLater) ?? [:]
        func isKept() -> Bool { (try? Data(contentsOf: file)) == contents }

        let older = history(directory)
        try check(older.clips.map(\.title) == ["Crossing 3", "Crossing 1"] && older.notice == nil && isKept() &&
                  older.hasUnreadable && !clips.hasUnreadable,
                  "A clip of a kind that only a later version knows isn't shown, but its file stays, and the history says that there is more")
        older.add(.text("Crossing 4"), at: date(4), limit: 200)
        older.remove([older.clips[1].id])
        let kept = try rows(in: directory)
        try check(kept.count == 3 && (kept[1] as NSDictionary).isEqual(to: row) && isKept(),
                  "Its row stays as it was too, in its place, while other clips come and go")
        try save(kept.map { isLater($0) ? $0 : changing("id", to: UUID().uuidString, in: $0) }, in: directory)
        try check(history(directory).clips == older.clips && (rows(in: directory) as NSArray).isEqual(to: kept) && isKept(),
                  "It also does when the ids in all the other rows are wrong")

        // Without its row, what this version leaves has to lead the later one to the clip.
        for (damage, saved) in [("is damaged", "{"), ("has a row without an id", "{\"rows\":[{}]}")] {
            try Data(saved.utf8).write(to: index)
            let rebuilt = history(directory)
            try check(rebuilt.clips == older.clips && rebuilt.notice == nil && isKept(), "When the index \(damage), its file stays all the same")
            // From here on this is the later version, which can read the file.
            try readable.write(to: file)
            let newer = history(directory)
            try check(newer.clips == [older.clips[0], clips.clips[1], older.clips[1]] && newer.text(of: later) == "Crossing 2",
                      "The later version then has the clip back in its place, with its pin and its text")
            try makeSnippet()
        }

        let stray = directory.appending(path: "clip-\(UUID().uuidString).json")
        try contents.write(to: stray)
        let last = history(directory)
        try check(last.clips == older.clips && isKept() && (try? Data(contentsOf: stray)) == contents,
                  "A file that only a later version can read stays even without a row")
        last.removeAll()
        try check(rows(in: directory).isEmpty && names(in: directory, prefix: "clip-").isEmpty && !last.hasUnreadable,
                  "Clear Everything removes both as well")
        try contents.write(to: stray)
        let bare = history(directory), isKnown = bare.clips.isEmpty && bare.hasUnreadable
        bare.add(.text("Crossing 5"), at: date(5), limit: 200)
        try check(isKnown && bare.hasUnreadable, "The history also says so when a file without a row is all there is, and still does after the next copy")
    }

    private static func checkSharedFolder(directory: URL) async throws {
        let first = history(directory), second = history(directory)
        first.add(.text("From the first"), at: date(1), limit: 200)
        second.add(.text("From the second"), at: date(2), limit: 200)
        first.add(.text("From the first again"), at: date(3), limit: 200)
        try check(first.clips.map(\.title) == ["From the first again", "From the second", "From the first"],
                  "Two running copies of Inkpluck keep each other's clips")
        second.remove([first.clips[2].id])
        first.setPin(1, for: first.clips[2].id)
        try check(first.clips.count == 2 && first.clips == history(directory).clips, "A clip that the other copy deleted doesn't come back")

        let start = date(10)
        try await withThrowingTaskGroup { group in
            for writer in 0..<4 {
                group.addTask {
                    let store = ClipStore(directory: directory)
                    for number in 0..<25 {
                        _ = try store.add(.text("Writer \(writer), copy \(number)"), at: start + Double(number), limit: 200)
                    }
                }
            }
            try await group.waitForAll()
        }
        try check(history(directory).clips.count == 102, "Copies saved at the same moment are all kept")
        first.removeAll()
        try check(history(directory).clips.isEmpty && names(in: directory, prefix: "clip-").isEmpty,
                  "Clearing also removes what the other copy has saved since")
    }

    /// Changes a file in place, as no copy of Inkpluck writes, with as many bytes as before and its old time put back. Its inode,
    /// time and size stay as they were, so a store that remembers what the file held can't tell that it changed.
    static func rewriteUnnoticed(_ file: URL, _ change: (String) -> String) throws {
        var before = stat(), after = stat()
        let saved = try Data(contentsOf: file), changed = Data(change(String(decoding: saved, as: UTF8.self)).utf8)
        guard stat(file.path, &before) == 0, changed.count == saved.count, changed != saved else {
            throw CheckFailure("The change to \(file.lastPathComponent) has to keep its size.")
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: changed)
        try handle.close()
        guard utimensat(AT_FDCWD, file.path, [before.st_atimespec, before.st_mtimespec], 0) == 0, stat(file.path, &after) == 0,
              after.st_ino == before.st_ino, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            throw CheckFailure("\(file.lastPathComponent) didn't keep its inode, time and size.")
        }
    }

    /// A store remembers the list it last read or saved, and reads the file again only when it is another one.
    private static func checkRememberedList(directory: URL) async throws {
        let store = ClipStore(directory: directory), index = directory.appending(path: "index.json")
        func titles() throws -> [String] { try store.snapshot().clips.map(\.title) }
        _ = try store.add(.text("Crossing 1"), at: date(1), limit: 200)
        try rewriteUnnoticed(index) { $0.replacing("Crossing 1", with: "Crossing 9") }
        try check(try titles() == ["Crossing 1"], "The list of texts is read from disk again only once its file has changed")
        try Data(contentsOf: index).write(to: index, options: .atomic)
        try check(try titles() == ["Crossing 9"], "A list that another running copy saved is read again, also with the same size")
        try Data(String(decoding: Data(contentsOf: index), as: UTF8.self).replacing("Crossing 9", with: "Crossing 8").utf8).write(to: index)
        try check(try titles() == ["Crossing 8"], "So is a list written over the old file")
        _ = try store.add(.text("Crossing 2"), at: date(2), limit: 200)
        try rewriteUnnoticed(index) { $0.replacing("Crossing 2", with: "Crossing 7") }
        try check(try titles() == ["Crossing 2", "Crossing 8"], "What a store saves is the list it remembers")

        // Two running copies, each with a store of its own, take turns at every kind of change.
        let shared = directory.appending(path: "shared")
        let stores = [ClipStore(directory: shared), ClipStore(directory: shared)]
        let query = TranscriptIndex.normalize("crossing")
        var missed: [Int] = []
        for step in 0..<54 {
            let store = stores[step % 2], clips = try store.snapshot().clips
            let some = clips.isEmpty ? nil : clips[step * 7 % clips.count]
            switch step % 9 {
            case 0, 1, 2: _ = try store.add(.text("Crossing \(step)"), at: date(Double(step)), limit: 12)
            case 3: _ = try store.add(.text("Crossing \(step - 3)"), at: date(Double(step)), limit: 12)
            case 4: if let some { _ = try store.update(some.id) { $0.clip.pin = Double(step) } }
            case 5: if let pinned = clips.first(where: { $0.pin != nil }) { _ = try store.update(pinned.id) { $0.clip.pin = nil } }
            case 6: if let some { _ = try store.update(some.id) { $0.text = "Ferry \(step)" } }
            case 7: if let some { _ = try store.remove([some.id]) }
            default: _ = try step % 18 == 8 ? store.removeOld(before: date(Double(step - 12))) : store.trim(to: 4)
            }
            let fresh = ClipStore(directory: shared), now = try fresh.snapshot(), found = await fresh.matches(query)
            for store in stores {
                let seen = try store.snapshot()
                if seen.clips != now.clips || seen.usedBytes != now.usedBytes { missed.append(step) }
                if await store.matches(query) != found { missed.append(step) }
            }
        }
        try check(missed.isEmpty, "Two stores on one folder, as two running copies have, always see each other's changes" +
                  (missed.isEmpty ? "" : ", but not at steps \(missed)"))
    }

    // MARK: Searching

    private static func checkSearch(directory: URL) async throws {
        let clips = history(directory)
        let letter = String(repeating: "Thank you for the revised floor plan. ", count: 200) + "The Café\n  GLAZE is by the door."
        clips.add(.text(letter), at: date(1), limit: 200)
        clips.add(.text("Old Quay"), at: date(2), limit: 200)
        clips.add(.files([URL(filePath: "/Volumes/Harbour/Open weekend/Studio lease.pdf"), URL(filePath: "/Volumes/Harbour/Rota.txt")]),
                  at: date(3), limit: 200)
        await clips.finish()
        let files = clips.clips[0].id, quay = clips.clips[1].id, long = clips.clips[2].id
        func found(_ query: String) async -> Set<UUID> { await clips.matches(TranscriptIndex.normalize(query)) }
        let deep = await found("cafe\u{301} glaze IS")
        try check(deep == [long], "Search looks through the whole text, whatever its case, its line breaks and the way its accents are stored")
        let byName = await found("rota.TXT"), byPath = await found("open weekend")
        try check(byName == [files] && byPath.isEmpty, "Search finds files by name, and not by folder")
        let shared = await found("O"), nothing = await found(" "), missing = await found("kiln")
        try check(shared == [files, quay, long] && nothing.isEmpty && missing.isEmpty, "Search finds every match, and nothing without a query")
        clips.edit(long, text: "The kiln room")
        let old = await found("glaze"), new = await found("kiln")
        try check(old.isEmpty && new == [long], "After an edit, search finds the new text and not the old one")

        // The edit arrives while the search is busy with an older, long text.
        clips.add(.text(String(repeating: "Thank you. ", count: 300_000)), at: date(0), limit: 200)
        let search = Task { await found("ferry") }
        try await Task.sleep(for: .milliseconds(50))
        clips.edit(quay, text: "Ferry from Old Quay")
        let during = await search.value
        try check(during == [quay], "A text that changes during a search is searched again")
    }

    /// One letter with tens of thousands of accents of two kinds took seconds to prepare for search, four times as long for
    /// twice as many. The search keeps 30 marks on a letter, as Unicode does in a stream-safe text.
    private static func checkManyAccents(directory: URL) async throws {
        func asBefore(_ text: String) -> String {
            text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let zalgo = String(repeating: "Z\u{301}\u{323}\u{334}\u{30A}\u{325}\u{301}\u{323}\u{334}\u{30A}\u{325}\u{301}\u{323}\u{334}\u{30A}\u{325}\u{301}\u{323}\u{334}\u{30A}\u{325} ",
                               count: 300)
        let ordinary = ["Saturday’s crossing leaves Old Quay at 08:15.\n  The Café GLAZE is by the door.", zalgo,
                        "報告 Straße İstanbul ﬁle 👩‍👩‍👧 🇬🇧 \u{5E9}\u{5DC}\u{5D5}\u{5DD} \u{915}\u{93F}", "e" + String(repeating: "\u{301}\u{323}", count: 15),
                        "\u{E01}" + String(repeating: "\u{E49}", count: 30)]
        try check(ordinary.allSatisfy { TranscriptIndex.normalize($0) == asBefore($0) },
                  "Ordinary texts, and letters with up to 30 accents, are prepared for search exactly as before")

        let clips = history(directory)
        let accents = "a" + String(repeating: "\u{301}\u{323}", count: 64_000) + " harbour"
        clips.add(.text(accents), at: date(1), limit: 200)
        clips.add(.text("The harbour"), at: date(2), limit: 200)
        await clips.finish()
        let started = ContinuousClock.now
        let found = await clips.matches(TranscriptIndex.normalize("harbour"))
        let took = ContinuousClock.now - started
        try check(found.count == 2 && took < .seconds(1), "A text with a letter with 128,000 accents of two kinds is searched at once (\(took))")
        let shown = ContinuousClock.now
        let missing = SearchMatch(TranscriptIndex.normalize("kiln"), in: accents, room: 24), there = SearchMatch(TranscriptIndex.normalize("harbour"), in: accents, room: 24)
        let looked = ContinuousClock.now - shown
        try check(missing == nil && there?.words == "harbour" && looked < .seconds(1), "So is its row's look for the words around a match (\(looked))")
        let many = await clips.matches(TranscriptIndex.normalize("a" + String(repeating: "\u{301}\u{323}", count: 40)))
        try check(many == [clips.clips[1].id], "A search with more accents on a letter than are kept still finds the text")
    }

    private static func checkLargeText(directory: URL) async throws {
        let clips = history(directory)
        let accents = "A" + String(repeating: "\u{0300}", count: 100_000)
        try check(Clip.title(of: accents).utf8.count < 10_000, "A title stays short, also when a single character is very long")
        let text = String(repeating: "Saturday’s crossing leaves Old Quay at 08:15.\n", count: 200_000) + "glaze"
        let started = ContinuousClock.now
        clips.add(.text(text), at: date(1), limit: 200)
        let time = ContinuousClock.now - started
        let id = clips.clips[0].id
        var start = mainThreadTime()
        let kept = clips.text(of: id), onMain = mainThreadTime() - start
        try check(kept == text, "A text of \(text.utf8.count / 1_000_000) MB is kept whole")
        start = mainThreadTime()
        let read = await clips.loadText(of: id), offMain = mainThreadTime() - start
        try check(read == text && offMain < onMain / 4, "A search reads all of it off the main thread (\(offMain) there instead of \(onMain))")
        try check(time < .milliseconds(500), "Saving it doesn't hold up the main thread (\(time))")
        let index = try Data(contentsOf: directory.appending(path: "index.json"))
        try check(index.count < 2000, "The index stays small")
        let found = await clips.matches("glaze")
        try check(found == [clips.clips[0].id], "Its last word is found")

        for number in 0..<300 { clips.add(.text("Crossing \(number)"), at: date(Double(number + 2)), limit: 1000) }
        let again = ContinuousClock.now
        clips.add(.text("One more"), at: date(500), limit: 1000)
        let oneMore = ContinuousClock.now - again
        try check(oneMore < .milliseconds(100), "Saving a short text beside 300 others is quick (\(oneMore))")
    }

    // MARK: Files

    /// Copies files as another app would, and waits until Inkpluck has lasting access to them.
    private static func add(_ urls: [URL], to clips: ClipHistory, at time: Double) async throws -> UUID {
        guard let capture = try capture(urls as [NSURL]) else { throw CheckFailure("The copied files weren't read.") }
        clips.add(capture, at: date(time), limit: 200)
        let id = clips.clips[0].id
        await clips.finish()
        _ = await clips.fileStates(of: id)
        return id
    }

    private static func makeFile(_ name: String, in folder: URL, bytes: Int = 1200) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try Data(repeating: 37, count: bytes).write(to: url)
        return url
    }

    private static func paths(on board: NSPasteboard) -> [String] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(\.lastPathComponent)
    }

    private static func checkFiles(directory: URL) async throws {
        let files = FileManager.default
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = directory.appending(path: "store"), documents = directory.appending(path: "Documents")
        let lease = try makeFile("Studio lease.pdf", in: documents)
        let clips = history(store)
        let id = try await add([lease], to: clips, at: 1)
        try await waitUntil("the file's size") { clips.clips[0].files[0].byteCount == 1200 }
        try check(clips.clips[0].title == "Studio lease.pdf" && clips.clips[0].files[0].isPDF && clips.clips[0].files[0].byteCount == 1200,
                  "A copied file shows its name and size")
        let kept = try Data(contentsOf: store.appending(path: "clip-\(id.uuidString).json"))
        try check(kept.range(of: Data(repeating: 37, count: 100)) == nil, "What is in the file isn't kept")

        // Looked at twice, as the bookmark spells the temporary folder's path its own way.
        _ = await clips.fileStates(of: id)
        clips.setPin(0, for: id)
        _ = try await add([lease], to: clips, at: 2)
        try check(clips.clips.count == 1 && clips.clips[0].id == id && clips.clips[0].pin == 0 && clips.clips[0].date == date(2),
                  "The same file copied again keeps its identity and its pin")

        let archive = directory.appending(path: "Archive")
        try files.createDirectory(at: archive, withIntermediateDirectories: true)
        let moved = archive.appending(path: "Signed lease.pdf")
        try files.moveItem(at: lease, to: moved)
        try Data(repeating: 37, count: 1500).write(to: moved)
        let restarted = history(store)
        var states = await restarted.fileStates(of: id) ?? []
        guard case .available(let found)? = states.first else { throw CheckFailure("A moved file is found: \(states)") }
        try check(found.resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path, "After a restart a moved and renamed file is found")
        let renamed = restarted.clips[0]
        try check(renamed.title == "Signed lease.pdf" && renamed.files[0].path.hasSuffix("Archive/Signed lease.pdf") && renamed.files[0].byteCount == 1500 &&
                  history(store).clips == restarted.clips, "Its row gets the new name, place and size")
        var done = await restarted.copy(id, plain: false, to: board)
        try check(done && paths(on: board) == ["Signed lease.pdf"], "Copying it gives back the file")

        let link = documents.appending(path: "Budget.txt"), links = directory.appending(path: "links")
        try files.createSymbolicLink(at: link, withDestinationURL: moved)
        let linked = history(links)
        let linkID = try await add([link], to: linked, at: 1)
        states = await linked.fileStates(of: linkID) ?? []
        try check(linked.clips[0].title == "Signed lease.pdf" && states.first?.url?.lastPathComponent == "Signed lease.pdf",
                  "A symbolic link goes by the name of the file that it leads to")
        linked.add(.files([link]), at: date(2), limit: 200)
        states = await linked.fileStates(of: linkID) ?? []
        try check(linked.clips.count == 1 && linked.clips[0].title == "Signed lease.pdf" && linked.clips[0].date == date(2),
                  "The same link copied again moves up instead of appearing twice")
        let target = try link.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        _ = try ClipStore(directory: links).update(linkID) {
            $0.clip.files[0].name = "Budget.txt"
            $0.clip.files[0].path = link.path
            $0.clip.files[0].bookmark = target
        }
        _ = await linked.fileStates(of: linkID)
        try check(history(links).clips[0].title == "Signed lease.pdf", "So does one that an earlier build saved under its own name")

        let trash = directory.appending(path: ".Trash")
        try files.createDirectory(at: trash, withIntermediateDirectories: true)
        let trashed = trash.appending(path: "Signed lease.pdf")
        try files.moveItem(at: moved, to: trashed)
        let version = board.changeCount
        states = await restarted.fileStates(of: id) ?? []
        done = await restarted.copy(id, plain: false, to: board)
        try check(states == [.missing] && !done && board.changeCount == version, "A file in the Trash is missing, and copying it writes nothing")
        try files.moveItem(at: trashed, to: moved)
        states = await restarted.fileStates(of: id) ?? []
        try check(states.first?.url != nil, "Put back from the Trash it is there again")
        try files.removeItem(at: moved)
        states = await restarted.fileStates(of: id) ?? []
        done = await restarted.copy(id, plain: false, to: board)
        try check(states == [.missing] && !done && board.changeCount == version && restarted.clips[0].title == "Signed lease.pdf",
                  "A deleted file is missing and keeps its name in the list")
    }

    private static func checkSeveralFiles(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let documents = directory.appending(path: "Documents")
        let urls = try ["Studio lease.pdf", "Rota.txt", "Floor plan.pdf"].map { try makeFile($0, in: documents, bytes: 100) }
        let clips = history(directory.appending(path: "store"))
        let id = try await add(urls, to: clips, at: 1)
        try await waitUntil("the files' sizes") { clips.clips[0].files.compactMap(\.byteCount).reduce(0, +) == 300 }
        try check(clips.clips[0].title == "Studio lease.pdf and 2 more", "Several files show the first one's name and how many more there are")
        try FileManager.default.removeItem(at: urls[0])
        let states = await clips.fileStates(of: id) ?? []
        try check(states.map { $0 == .missing } == [true, false, false], "Every file has its own state")
        var done = await clips.copy(id, plain: false, to: board)
        try check(done && paths(on: board) == ["Rota.txt", "Floor plan.pdf"], "Copying several files gives back those that are still there")
        for url in urls.dropFirst() { try FileManager.default.removeItem(at: url) }
        done = await clips.copy(id, plain: false, to: board)
        try check(!done && paths(on: board).count == 2, "Once all are gone nothing is copied")
    }

    /// Files on a disk that answers once the check lets it.
    private final class SleepingDisk: ClipHistory {
        private(set) var asked: CheckedContinuation<Void, Never>?

        override func fileStates(of id: UUID, first count: Int = .max) async -> [FileState]? {
            await withCheckedContinuation { asked = $0 }
            return await super.fileStates(of: id, first: count)
        }

        func wake() {
            asked?.resume()
            asked = nil
        }
    }

    private static func checkSlowDisk(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = directory.appending(path: "store")
        let id = try await add([try makeFile("Studio lease.pdf", in: directory)], to: history(store), at: 1)
        let clips = SleepingDisk(store: ClipStore(directory: store))
        clips.start()
        func copy(meanwhile act: () -> Void) async throws -> Bool {
            let copy = Task { await clips.copy(id, plain: false, to: board) }
            try await waitUntil("the disk being asked") { clips.asked != nil }
            act()
            clips.wake()
            return await copy.value
        }
        let late = try await copy {
            board.clearContents()
            board.setString("Old Quay", forType: .string)
        }
        try check(!late && board.string(forType: .string) == "Old Quay" && paths(on: board).isEmpty,
                  "A file whose disk answers late doesn't replace what was copied meanwhile")
        let undisturbed = try await copy {}
        try check(undisturbed && paths(on: board) == ["Studio lease.pdf"], "With nothing copied meanwhile it is copied once the disk answers in time")
    }

    private static func checkFolders(directory: URL) async throws {
        let photos = directory.appending(path: "Open studio photos")
        _ = try makeFile("one.txt", in: photos, bytes: 1000)
        _ = try makeFile("two.txt", in: photos.appending(path: "Saturday"), bytes: 500)
        let elsewhere = try makeFile("large.txt", in: directory.appending(path: "Elsewhere"), bytes: 90_000)
        try FileManager.default.createSymbolicLink(at: photos.appending(path: "link"), withDestinationURL: elsewhere.deletingLastPathComponent())
        let clips = history(directory.appending(path: "store"))
        let id = try await add([photos], to: clips, at: 1)
        try await waitUntil("the folder's size") { clips.clips[0].files[0].byteCount != nil }
        try check(clips.clips[0].files[0].isFolder && clips.clips[0].files[0].byteCount == 1500, "A folder's size counts everything in it, without following links")
        let states = await clips.fileStates(of: id) ?? []
        guard case .available? = states.first, clips.clips[0].files[0].byteCount == 1500 else {
            throw CheckFailure("A folder keeps its size: \(states)")
        }
        try check(CopiedFile.folderSize(at: photos, before: .now) == nil && CopiedFile.folderSize(at: elsewhere, before: .now + .seconds(5)) == nil,
                  "A folder that takes too long to count has no size, and neither has a file")
    }

    /// A named pipe answers whoever opens it only once something writes to it. Copies of one must not hold up the rest of Inkpluck.
    private static func checkPipes(directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pipe = directory.appending(path: "Kiln log")
        guard mkfifo(pipe.path, 0o600) == 0 else { throw CheckFailure("Could not make a named pipe.") }
        // Whatever waits to read the pipe goes on once something opens it for writing.
        defer {
            let writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }
        let folder = directory.appending(path: "store")
        let clips = history(folder)
        clips.add(.text("Glaze firing at 1240 degrees"), at: date(0), limit: 200)
        let text = clips.clips[0].id
        guard let copied = try capture([pipe as NSURL]) else { throw CheckFailure("The copied pipe wasn't read.") }
        // Swift has as many shared threads for this work as the Mac has cores, and each copy could keep one waiting for good.
        for time in 1...ProcessInfo.processInfo.activeProcessorCount + 1 { clips.add(copied, at: date(Double(time)), limit: 200) }
        let pipeRow = clips.clips[0].id
        clips.add(.files([try makeFile("Studio lease.pdf", in: directory)]), at: date(100), limit: 200)
        let lease = clips.clips[0].id

        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let png = pixels.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not draw a picture.") }
        let pictures = HistoryStore(directory: directory.appending(path: "history")), texts = ClipStore(directory: folder)
        // The main thread waits without Swift's shared threads, as they may all be taken.
        let finished = DispatchSemaphore(value: 0)
        let others = Task.detached(priority: Task.currentPriority) { () -> Bool in
            defer { finished.signal() }
            try? await Task.sleep(for: .milliseconds(50))
            let picture = try? await pictures.insert(ImageImport.decode(.bytes(png)))
            let found = await texts.matches(TranscriptIndex.normalize("glaze"))
            await clips.finish()
            return picture != nil && found == [text]
        }
        try check(signalled(finished, within: 10),
                  "After many copies of a named pipe, waits still end, pictures are saved, searches answer and Inkpluck can quit")
        try check(await others.value, "The picture is saved and the search finds the text")

        let start = ContinuousClock.now
        async let pipeStates = clips.fileStates(of: pipeRow)
        async let leaseStates = clips.fileStates(of: lease)
        _ = await (pipeStates, leaseStates)
        let waited = ContinuousClock.now - start
        try check(waited < .seconds(8), "A look at the pipe's row, and at a file copied after it, ends within seconds (\(waited))")
    }

    /// Making a bookmark opens the file. Only files and folders get one, so that nothing waits for a named pipe.
    private static func checkBookmarks(directory: URL) async throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let pipe = directory.appending(path: "Kiln log"), pipeLink = directory.appending(path: "Kiln log link")
        guard mkfifo(pipe.path, 0o600) == 0 else { throw CheckFailure("Could not make a named pipe.") }
        try files.createSymbolicLink(at: pipeLink, withDestinationURL: pipe)
        defer {
            let writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }
        let lease = try makeFile("Studio lease.pdf", in: directory), photos = directory.appending(path: "Open studio photos")
        _ = try makeFile("one.txt", in: photos)
        let leaseLink = directory.appending(path: "Lease link")
        try files.createSymbolicLink(at: leaseLink, withDestinationURL: lease)
        let store = directory.appending(path: "store")
        let clips = history(store)
        func copy(_ url: URL, at time: Double) throws -> UUID {
            guard let copied = try capture([url as NSURL]) else { throw CheckFailure("\(url.lastPathComponent) wasn't read.") }
            clips.add(copied, at: date(time), limit: 200)
            return clips.clips[0].id
        }
        let pipeRow = try copy(pipe, at: 1), pipeLinkRow = try copy(pipeLink, at: 2)
        let others = try [lease, photos, leaseLink].enumerated().map { try copy($1, at: Double(3 + $0)) }

        var start = ContinuousClock.now
        await clips.finish()
        var waited = ContinuousClock.now - start
        try check(waited < .seconds(1.5), "Quitting right after a named pipe was copied doesn't wait for it (\(waited))")
        start = .now
        let states = (await clips.fileStates(of: pipeRow) ?? [], await clips.fileStates(of: pipeLinkRow) ?? [])
        waited = ContinuousClock.now - start
        try check(states.0.map(\.url?.path) == [pipe.path] && states.1.map(\.url?.path) == [pipeLink.path] && waited < .seconds(1.5),
                  "A copied named pipe, and a link to one, are looked at at once (\(waited))")
        let saved = ClipStore(directory: store)
        func bookmark(_ id: UUID) throws -> Data? { try saved.contents(of: id).clip.files[0].bookmark }
        try check(try bookmark(pipeRow) == nil && bookmark(pipeLinkRow) == nil, "Neither gets a bookmark, as making one would open the pipe")
        try check(try others.allSatisfy { try bookmark($0) != nil }, "A file, a folder and a link to a file still get one")
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let copiedBack = await clips.copy(pipeRow, plain: false, to: board)
        try check(copiedBack && paths(on: board) == ["Kiln log"], "A click on the pipe's row copies it")
    }

    /// A copied file that stops answering, as on a server that hangs. The others wait for it in turn, but nothing else does, and
    /// they don't wait for ever.
    private static func checkFileNotAnswering(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let gate = FileGate(holding: "On the server.txt")
        defer { gate.open() }
        let folder = directory.appending(path: "store")
        let clips = ClipHistory(store: ClipStore(directory: folder, beforeLooking: { gate.look(at: $0) }))
        clips.start()
        clips.add(.text("Glaze firing at 1240 degrees"), at: date(0), limit: 200)
        let text = clips.clips[0].id
        let server = try makeFile("On the server.txt", in: directory)
        // Swift has as many shared threads for this work as the Mac has cores, and each look could keep one waiting for good.
        for time in 1...ProcessInfo.processInfo.activeProcessorCount + 1 { clips.add(.files([server]), at: date(Double(time)), limit: 200) }
        clips.add(.files([try makeFile("Studio lease.pdf", in: directory)]), at: date(100), limit: 200)
        let lease = clips.clips[0].id

        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let png = pixels.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not draw a picture.") }
        let pictures = HistoryStore(directory: directory.appending(path: "history")), texts = ClipStore(directory: folder)
        // The main thread waits without Swift's shared threads, as they may all be taken.
        let finished = DispatchSemaphore(value: 0)
        let others = Task.detached(priority: Task.currentPriority) { () -> Bool in
            defer { finished.signal() }
            let picture = try? await pictures.insert(ImageImport.decode(.bytes(png)))
            let found = await texts.matches(TranscriptIndex.normalize("glaze"))
            await clips.finish()
            return picture != nil && found == [text]
        }
        try check(signalled(finished, within: 10),
                  "While a copied file doesn't answer, waits still end, pictures are saved, searches answer and Inkpluck can quit")
        try check(await others.value, "The picture is saved and the search finds the text")

        var answeredAgain: [UUID] = []
        clips.answeredAgain = { answeredAgain.append($0) }
        let start = ContinuousClock.now
        let look = Task { await clips.fileStates(of: lease) }
        // The check doesn't wait for ever either.
        try await waitUntil("the look to give up", timeout: .seconds(10)) { clips.unanswered.contains(lease) }
        let waited = ContinuousClock.now - start, states = await look.value
        try check(states == nil && waited > .seconds(4.5) && waited < .seconds(8),
                  "A look at another file that waits for it gives up after about five seconds, without calling it missing (\(waited))")
        gate.open()
        let copied = await clips.copy(lease, plain: false, to: board)
        try check(copied && paths(on: board) == ["Studio lease.pdf"] && !clips.unanswered.contains(lease),
                  "Once the file answers, the other one is copied")
        _ = await clips.fileStates(of: lease)
        try check(answeredAgain == [lease], "The list hears once that its files answer again, so that it no longer says to try again")
    }

    /// Waits on the main thread, which needs none of Swift's shared threads.
    private static func signalled(_ semaphore: DispatchSemaphore, within seconds: Double) -> Bool {
        semaphore.wait(timeout: .now() + seconds) == .success
    }

    /// AppKit can keep the main thread busy while it waits for the app to finish, so finishing can't need it.
    private static func checkQuitAfterCopy(directory: URL) throws {
        let store = directory.appending(path: "store")
        let lease = try makeFile("Studio lease.pdf", in: directory)
        let clips = history(store)
        guard let capture = try capture([lease as NSURL]) else { throw CheckFailure("The copied file wasn't read.") }
        clips.add(capture, at: date(1), limit: 200)
        try check(clips.clips.map(\.title) == ["Studio lease.pdf"] && clips.clips[0].files[0].isPDF, "A copied file is in the list at once")
        let finished = DispatchSemaphore(value: 0)
        Task.detached {
            await clips.finish()
            finished.signal()
        }
        try check(finished.wait(timeout: .now() + 10) == .success, "Quitting right after a copy doesn't wait for the main thread")
        let files = try ClipStore(directory: store).contents(of: clips.clips[0].id).clip.files
        try check(files[0].bookmark != nil && files[0].byteCount == 1200, "By then Inkpluck has lasting access to the file")
    }

    private static func checkQuickCopies(directory: URL) async throws {
        let urls = try (1...20).map { try makeFile("Crossing \($0).txt", in: directory.appending(path: "Documents"), bytes: $0) }
        let clips = history(directory.appending(path: "store"))
        for (index, url) in urls.enumerated() {
            clips.add(.files([url]), at: date(Double(index)), limit: 200)
            // The same file twice in a row, before the first copy has been looked at.
            clips.add(.files([url]), at: date(Double(index) + 0.2), limit: 200)
            clips.add(.text("Text \(index + 1)"), at: date(Double(index) + 0.5), limit: 200)
        }
        let expected = (1...20).reversed().flatMap { ["Text \($0)", "Crossing \($0).txt"] }
        try check(clips.clips.map(\.title) == expected, "Files and texts copied in quick succession keep their order")
        clips.remove([clips.clips[1].id])
        await clips.finish()
        try await waitUntil("the files' sizes") { clips.clips.allSatisfy { $0.files.allSatisfy { $0.byteCount != nil } } }
        try check(clips.clips.map(\.title) == expected.filter { $0 != "Crossing 20.txt" } && history(directory.appending(path: "store")).clips == clips.clips,
                  "Looking at the files changes neither the order nor what was deleted meanwhile")
    }
}

/// Keeps every look at one file waiting until the check opens it, as a disk or a server that has stopped answering would.
final class FileGate: Sendable {
    private let name: String
    private let opened = DispatchSemaphore(value: 0)

    init(holding name: String) { self.name = name }

    /// On the queue for copied files, before each file is looked at.
    func look(at path: String) {
        guard URL(filePath: path).lastPathComponent == name else { return }
        opened.wait()
        // So does the next look that waits.
        opened.signal()
    }

    func open() { opened.signal() }
}
