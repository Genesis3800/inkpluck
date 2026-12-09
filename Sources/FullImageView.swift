import AppKit
import SwiftUI

@MainActor
final class FullViewPresenter: NSObject, NSWindowDelegate {
    private let model: PanelModel
    private var window: NSWindow?

    init(model: PanelModel) { self.model = model }

    func show() {
        model.setFullViewOpen(true)
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let space = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let size = CGSize(width: min(1040, space.width - 32), height: min(760, space.height - 64))
        let window = InkpluckWindow(contentRect: CGRect(origin: .zero, size: size),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false, screen: screen)
        window.title = "Inkpluck — Full View"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.identifier = NSUserInterfaceItemIdentifier("InkpluckFullView")
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.copyTableAtCaret = { [weak model] in
            guard let model, model.canCopyTable else { return false }
            model.copyTable()
            return true
        }
        window.contentView = NSHostingView(rootView: FullImageView(model: model))
        window.setContentSize(size)
        window.contentMinSize = CGSize(width: min(480, size.width), height: min(480, size.height))
        window.delegate = self
        window.setFrameOrigin(NSPoint(x: space.midX - window.frame.width / 2,
                                      y: space.midY - window.frame.height / 2))
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.setFullViewOpen(false)
        window = nil
    }
}

struct FullImageView: View {
    let model: PanelModel
    @State private var zoom = CanvasZoom()
    @State private var previewFocused = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    Text("Inkpluck — Full View").fixedSize()
                    Text("Full View").fixedSize()
                }
                .font(.headline)
                Spacer(minLength: 2)
                if model.mode == .verify, model.result != nil {
                    ControlGroup {
                        Button(action: zoom.zoomOut) { Image(systemName: "minus") }
                            .accessibilityLabel("Zoom out").help("Zoom out")
                            .keyboardShortcut("-", modifiers: .command)
                        Button { zoom.actualSize() } label: {
                            Text(verbatim: "\(zoom.percent)%").monospacedDigit()
                        }
                        .accessibilityLabel("Actual size, current zoom \(zoom.percent) percent")
                        .help("Actual size (100%)")
                        Button(action: zoom.zoomIn) { Image(systemName: "plus") }
                            .accessibilityLabel("Zoom in").help("Zoom in")
                            .keyboardShortcut("=", modifiers: .command)
                    }
                    Button("Fit", action: zoom.fit).help("Fit the whole image in the window")
                }
                if model.canCopyAll {
                    Button(model.mode == .transcript ? "Show Image" : "Show Transcript") {
                        model.changeMode(model.mode == .transcript ? .verify : .transcript)
                    }
                }
            }
            .controlSize(.small)
            .padding(.leading, 80).padding(.trailing, 14)
            .frame(height: 40)
            Divider()
            PanelContent(model: model, zoom: zoom)
            Divider()
            CopyFooter(model: model, previewFocused: $previewFocused)
        }
        .background(PanelPalette.window)
        .ignoresSafeArea(.container, edges: .top)
        .onPasteCommand(of: previewFocused ? [] : ImageImport.acceptedTypes, perform: model.paste)
    }
}
