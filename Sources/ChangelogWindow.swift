import AppKit
import SwiftUI

/// The Changelogs window: every release's notes, newest first, drawn from the CHANGELOG.md built into the app.
struct ChangelogView: View {
    let blocks: [ChangelogBlock]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if blocks.isEmpty {
                    Text("No changelogs in this build.")
                        .foregroundStyle(PanelPalette.secondaryText)
                }
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    row(block)
                }
            }
            .font(.system(size: 13))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .environment(\.openURL, OpenURLAction { url in
            ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
        .frame(minWidth: 420, idealWidth: 560, minHeight: 320, idealHeight: 620)
        .background(PanelPalette.window)
    }

    @ViewBuilder
    private func row(_ block: ChangelogBlock) -> some View {
        switch block {
        case .title(let text):
            Text(inline(text))
                .font(.system(size: 26, weight: .bold))
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
        case .version(let version, let note):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(inline(version)).font(.system(size: 17, weight: .semibold))
                if !note.isEmpty {
                    Text(inline(note)).font(.system(size: 12)).foregroundStyle(PanelPalette.secondaryText)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        case .heading(let text):
            Text(inline(text))
                .font(.system(size: 14, weight: .semibold))
                .padding(.top, 8)
                .padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: "•").accessibilityHidden(true)
                Text(inline(text)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 4)
            .padding(.vertical, 2)
        case .line(let text):
            Text(inline(text))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 1)
        case .divider:
            Divider().padding(.vertical, 14)
        case .gap:
            Color.clear.frame(height: 8)
        }
    }

    /// Links, bold, italics and code inside a line. Anything that isn't valid Markdown shows as written.
    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

@MainActor
final class ChangelogWindowController {
    private var window: NSWindow?

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        // Built again each time, so the window always shows the notes this build carries.
        window.contentView = NSHostingView(rootView: ChangelogView(blocks: Changelog.blocks(from: Changelog.bundled() ?? "")))
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = InkpluckWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 620),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Changelogs"
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.15, alpha: 1) : .white
        }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        return window
    }
}
