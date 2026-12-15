import SwiftUI

/// Everything in the clipboard window: the list, which never moves, and the side pane to its left or right.
struct ClipboardView: View {
    let model: ClipboardModel
    var actions = WindowActions()
    var body: some View { Color.clear }
}
