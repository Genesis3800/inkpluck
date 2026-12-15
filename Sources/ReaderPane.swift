import SwiftUI

/// The side pane for a picture or a PDF page: its header with Close, Save Image and Copy Image, and the reader.
struct ReaderPane: View {
    let model: ClipboardModel
    var body: some View { Color.clear }
}

/// The picture with the tools below it. It works on its own, without the list.
struct ReaderView: View {
    let reader: PanelModel
    var body: some View { Color.clear }
}
