import Foundation

/// Include the signed enclosure and notes, since a release can change without changing its build number.
struct UpdateArtifact: Equatable {
    let fileURL: URL?
    let properties: NSDictionary
}

struct UpdateOfferRecheck {
    enum Decision { case present, install, reject }
    private enum State {
        case idle, endingOffer(UpdateArtifact), checking(UpdateArtifact)
    }
    private var state = State.idle

    mutating func request(_ offer: UpdateArtifact) {
        state = .endingOffer(offer)
    }

    mutating func finishCycle() -> Bool {
        if case let .endingOffer(offer) = state {
            state = .checking(offer)
            return true
        }
        state = .idle
        return false
    }

    mutating func evaluate(_ offer: UpdateArtifact, freshSignedCheck: Bool) -> Decision {
        guard case let .checking(accepted) = state else { return .present }
        state = .idle
        guard freshSignedCheck else { return .reject }
        return offer == accepted ? .install : .present
    }
}

/// Sparkle starts its external installer during extraction. Once armed it can
/// install on exit even before the host receives the Ready to Install callback.
enum UpdateInstallationStage: Equatable {
    case idle, extracting(String), ready(String), cancelling

    var buildOnQuit: String? {
        switch self {
        case .idle, .cancelling: nil
        case let .extracting(build), let .ready(build): build
        }
    }
}

/// Install and Relaunch and an ordinary Quit can arrive during the same editor save.
@MainActor
final class UpdateEditorCheckpoint {
    typealias Reply = @MainActor (Bool) -> Void
    typealias Start = (@escaping Reply) -> Void

    private final class Pending {
        var replies: [Reply] = []
    }
    private var pending: Pending?
    private var paused = false

    func save(start: Start, reply: @escaping Reply) {
        if let pending {
            pending.replies.append(reply)
            return
        }
        let request = Pending()
        request.replies = [reply]
        pending = request
        paused = true
        start { [self] success in
            guard pending === request else { return }
            pending = nil
            paused = success
            for reply in request.replies { reply(success) }
        }
    }

    /// Sparkle installs an already-prepared update on exit even if the user never requests relaunch.
    func checkpointForQuit(preparedBuild: String?, start: Start, recordBuild: @escaping @MainActor (String) -> Void,
                           reply: @escaping Reply) -> Bool {
        guard let preparedBuild else { return false }
        save(start: start) { success in
            if success { recordBuild(preparedBuild) }
            reply(success)
        }
        return true
    }

    @discardableResult
    func reset() -> Bool {
        let request = pending
        let wasActive = paused
        pending = nil
        paused = false
        if let request {
            for reply in request.replies { reply(false) }
        }
        return wasActive
    }
}

/// Opens an alert, which waits for its answer in a run loop of its own. Opened from inside work on the main queue, as Sparkle's
/// calls and tasks are, that loop would hold up all other work on the main thread until the answer, and no copy would be saved
/// meanwhile. So the alert opens from the run loop once that work is done, and not while a menu is open or Quit waits.
@MainActor
func openAlert(_ alert: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { alert() } }
}
