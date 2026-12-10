import AppKit
import SwiftUI

@main
struct InkpluckApp: App {
    @NSApplicationDelegateAdaptor(InkpluckDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: delegate.model, updates: delegate.updates, openSettings: delegate.openSettings,
                      openFullView: delegate.openFullView, openAbout: delegate.openAbout)
        } label: {
            Image("InkpluckMenuBar", label: Text("Inkpluck"))
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class InkpluckDelegate: NSObject, NSApplicationDelegate {
    let model = PanelModel(historyStore: HistoryStore())
    #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
    let updates = InkpluckUpdates()
    #else
    // An ad-hoc hardened release cannot load a framework signed by another team.
    let updates: (any UpdateChecking)? = nil
    #endif
    private lazy var settings = SettingsWindowPresenter(model: model, updates: updates)
    private lazy var fullView = FullViewPresenter(model: model)
    private let about = AboutWindowController()
    private var finishingHistory = false

    func openFullView() { fullView.show() }

    func openAbout() { about.show() }

    func openSettings(_ pane: SettingsPane) { settings.show(pane) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.startHistory(restoringAfterUpdate: updates?.didJustUpdate == true)
        Task(name: "Prepare table recognition", priority: .utility) { await DocumentLayout.prepare() }
        #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
        updates?.prepareForRelaunch = model.prepareForUpdateRelaunch
        updates?.finishEditingForRelaunch = model.finishEditingForUpdate
        updates?.resumeAfterFailedRelaunch = model.resumeAfterFailedUpdate
        updates?.start()
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !finishingHistory else { return .terminateLater }
        guard let writes = model.stopHistoryCapture() else { return .terminateNow }
        finishingHistory = true
        Task(name: "Finish image history before quitting") { @concurrent in
            await writes.value
            // AppKit waits in a nested modal run loop. A main-queue task may be the
            // caller of terminate(), so deliver the reply directly in that run loop.
            let loop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(loop, RunLoop.Mode.modalPanel.rawValue as CFString) {
                MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            CFRunLoopWakeUp(loop)
        }
        return .terminateLater
    }
}
