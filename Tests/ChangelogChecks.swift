import AppKit
import SwiftUI

/// The Changelogs window reads CHANGELOG.md, the single source of every release's notes.
@MainActor
enum ChangelogChecks {
    static func run() async throws {
        try checkBlocks()
        try checkRepositoryFile()
        try await checkWindow()
        try await checkUpdatedNotice()
    }

    private final class Presses { var close = 0, changelogs = 0 }

    private static func checkUpdatedNotice() async throws {
        let presses = Presses()
        let window = PanelWindow(UpdatedNotice(close: { presses.close += 1 }, openChangelogs: { presses.changelogs += 1 }), width: 700)
        defer { window.close() }
        try await ReadingChecks.settle(0.1)
        func press(_ label: String) -> Bool {
            window.host.layoutSubtreeIfNeeded()
            func search(_ element: AnyObject) -> AnyObject? {
                if element.accessibilityLabel?() == label { return element }
                for child in element.accessibilityChildren?() ?? [] { if let found = search(child as AnyObject) { return found } }
                return nil
            }
            return search(window.host)?.accessibilityPerformPress?() ?? false
        }
        try check(window.hasElement(labelled: "Close") && window.hasElement(labelled: "See Changelogs"),
                  "After an update, the line offers See Changelogs and a Close button")
        try check(press("See Changelogs") && presses.changelogs == 1 && presses.close == 0, "See Changelogs opens the Changelogs")
        try check(press("Close") && presses.close == 1, "The circled cross closes the line")
    }

    private static func checkBlocks() throws {
        let markdown = """
        <!--
        ## 9.9.9
        - Only for whoever writes the file.
        -->
        # Inkpluck Changelogs

        ## 1.0.1 · Build 31 · 18 December 2026

        - Large screenshots open **faster**.
        * See [the release](https://example.com/notes).
        First line of a paragraph
        second line keeps its own line.

        ---


        ## 1.0.0
        ### Fixed
        - First release.
        """
        let blocks = Changelog.blocks(from: markdown)
        try check(blocks == [
            .title("Inkpluck Changelogs"), .gap,
            .version("1.0.1", note: "Build 31 · 18 December 2026"), .gap,
            .bullet("Large screenshots open **faster**."), .bullet("See [the release](https://example.com/notes)."),
            .line("First line of a paragraph"), .line("second line keeps its own line."),
            .divider,
            .version("1.0.0", note: ""), .heading("Fixed"), .bullet("First release."),
        ], "Changelogs read headings, version notes, bullets, lines and dividers, and skip comments")
        try check(Changelog.blocks(from: "## 2.0.0 — Build 40\n-not a bullet\n***\n\n\n") ==
                  [.version("2.0.0", note: "Build 40"), .line("-not a bullet"), .divider],
                  "A dash without a space stays text, and blank lines after the last divider are dropped")
        try check(Changelog.blocks(from: "<!-- an unfinished comment\n## 1.0.0") == [],
                  "An unfinished comment hides the rest of the file rather than showing it")
    }

    private static func checkRepositoryFile() throws {
        let text = try String(contentsOfFile: "CHANGELOG.md", encoding: .utf8)
        let blocks = Changelog.blocks(from: text)
        guard let newest = blocks.first(where: { if case .version = $0 { true } else { false } }),
              case .version(let version, _) = newest else { throw CheckFailure("CHANGELOG.md has no version heading.") }
        let bullets = blocks.drop(while: { $0 != newest }).dropFirst().prefix { if case .version = $0 { false } else { true } }
            .filter { if case .bullet = $0 { true } else { false } }
        try check(!version.isEmpty && !bullets.isEmpty, "CHANGELOG.md starts with a version that has bullet points")
        try check(!text.contains("<!--") || text.contains("-->"), "Every comment in CHANGELOG.md is closed")
    }

    private static func checkWindow() async throws {
        for dark in [false, true] {
            let view = ChangelogView(blocks: Changelog.blocks(from: try String(contentsOfFile: "CHANGELOG.md", encoding: .utf8)))
            let host = NSHostingView(rootView: view)
            let window = NSPanel(contentRect: CGRect(x: -20000, y: -20000, width: 560, height: 620),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CheckFailure("No bitmap for Changelogs.") }
            host.cacheDisplay(in: host.bounds, to: rep)
            // The title's dark or light letters must show on the window colour, near the top left.
            var inked = 0
            for x in stride(from: 30, to: 300, by: 3) {
                for y in stride(from: 6, to: 60, by: 3) {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceGray) else { continue }
                    if dark ? color.whiteComponent > 0.6 : color.whiteComponent < 0.4 { inked += 1 }
                }
            }
            try check(inked > 20, "Changelogs draw their title in \(dark ? "dark" : "light") mode")
        }
    }
}
