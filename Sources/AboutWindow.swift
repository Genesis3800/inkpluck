import AppKit
import SwiftUI

struct AboutView: View {
    let version: String?
    var build: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 82, height: 82)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Inkpluck")
                        .font(.system(size: 32, weight: .bold))
                    if let version {
                        Text("Version \(version)").foregroundStyle(PanelPalette.secondaryText)
                            .help(build.map { "Build " + $0 } ?? "Version " + version)
                    }
                }
            }
            HStack(spacing: 10) {
                aboutLink("Website", icon: Image(systemName: "globe"), url: "https://inkpluck.app")
                aboutLink("GitHub", icon: Image("GitHubMark"), url: "https://github.com/Genesis3800/inkpluck")
                aboutLink("Support", icon: Image(systemName: "envelope"), url: "mailto:support@inkpluck.app")
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "© 2026 Priyank Gupta")
                HStack(spacing: 3) {
                    Text("Built with love, by Priyank Gupta")
                    Link(destination: URL(string: "https://x.com/PriyankGupta03")!) {
                        Image("XMark").resizable().scaledToFit()
                            .frame(width: 12, height: 12)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Priyank Gupta on X")
                    .help("Priyank Gupta on X")
                }
            }
            .foregroundStyle(PanelPalette.secondaryText)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(width: 492, alignment: .leading)
        .background(PanelPalette.window)
    }

    private func aboutLink(_ title: LocalizedStringKey, icon: Image, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 7) {
                icon.resizable().scaledToFit().frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 8))
    }
}

@MainActor
final class AboutWindowController {
    private lazy var window: NSWindow = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let content = NSHostingView(rootView: AboutView(version: version, build: build))
        let window = InkpluckWindow(contentRect: CGRect(origin: .zero, size: content.fittingSize),
                                   styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "About Inkpluck"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(white: 0.15, alpha: 1) : .white
        }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = content
        window.center()
        return window
    }()

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
