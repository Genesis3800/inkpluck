import AppKit
import SwiftUI

@main
struct InkpluckApp: App {
    @NSApplicationDelegateAdaptor(InkpluckDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: delegate.model, updates: delegate.updates, openSettings: delegate.openSettings,
                      openAbout: delegate.openAbout, openChangelogs: delegate.openChangelogs, keepsOnScreen: true,
                      activatesApp: true)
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
    private let about = AboutWindowController()
    private let changelogs = ChangelogWindowController()
    private var finishingHistory = false

    func openAbout() { about.show() }

    func openChangelogs() { changelogs.show() }

    func openSettings(_ pane: SettingsPane) { settings.show(pane) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.startHistory(restoringAfterUpdate: updates?.didJustUpdate == true)
        #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
        updates?.finishEditingForRelaunch = model.finishEditingForUpdate
        updates?.resumeAfterFailedRelaunch = model.resumeAfterFailedUpdate
        updates?.start()
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !finishingHistory else { return .terminateLater }
        #if DEBUG || INKPLUCK_DIRECT_DOWNLOAD
        finishingHistory = true
        if updates?.checkpointForQuit({ [self] saved in
            if saved {
                finishQuit(after: model.stopHistoryCapture())
            } else {
                finishingHistory = false
                Self.replyToQuit(false)
            }
        }) == true {
            return .terminateLater
        }
        #endif
        guard let writes = model.stopHistoryCapture() else { return .terminateNow }
        finishingHistory = true
        finishQuit(after: writes)
        return .terminateLater
    }

    private func finishQuit(after writes: Task<Void, Never>?) {
        Task(name: "Finish image history before quitting") { @concurrent in
            await writes?.value
            Self.replyToQuit(true)
        }
    }

    // AppKit may be waiting inside the main-queue action that called terminate().
    private nonisolated static func replyToQuit(_ allow: Bool) {
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, RunLoop.Mode.modalPanel.rawValue as CFString) {
            MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: allow) }
        }
        CFRunLoopWakeUp(loop)
    }
}
