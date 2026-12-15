import SwiftUI

/// The list: the search bar, the rows, and the bottom bar with Pause.
struct ListPane: View {
    let model: ClipboardModel
    var actions = WindowActions()
    var body: some View { Color.clear }
}

/// What the window's menu and notices open. The app sets these.
struct WindowActions {
    var updates: (any UpdateChecking)?
    var openSettings: (SettingsPane) -> Void = { _ in }
    var openAbout: () -> Void = {}
    var openChangelogs: () -> Void = {}
}
