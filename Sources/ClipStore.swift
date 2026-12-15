import Foundation

/// Keeps copied texts, links, colours and file locations on disk, beside the image history but apart from it.
final class ClipStore: Sendable {
    let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "PicTexter/Clips", directoryHint: .isDirectory)
    }
}
