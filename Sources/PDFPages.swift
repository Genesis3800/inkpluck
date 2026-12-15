import CoreGraphics
import Foundation
import Observation

/// The pages of one copied PDF, shown in the reader one at a time.
@MainActor
@Observable
final class PDFPages {
    enum State: Equatable {
        case closed, opening
        /// The file is still in iCloud.
        case downloading
        case ready, missing, locked, unreadable
    }
    private(set) var state: State = .closed
    private(set) var clip: UUID?
    private(set) var pageCount = 0
    /// Starts at 0.
    private(set) var page = 0

    /// Shows a page's picture in the reader. The identifier stays the same for the same page of the same file.
    @ObservationIgnored var show: (_ pixels: CGImage, _ pixelsPerPoint: CGFloat, _ id: UUID) -> Void = { _, _, _ in }

    /// Opens the file that `locate` finds, on the page it was last on.
    func open(_ clip: UUID, locating locate: @escaping () async -> FileState) { self.clip = clip }
    func go(to page: Int) {}
    func close() { clip = nil }
}
