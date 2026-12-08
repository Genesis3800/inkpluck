import Observation
import ServiceManagement

@MainActor
@Observable
final class LoginItem {
    private let service = SMAppService.mainApp
    private var status: SMAppService.Status
    private(set) var errorMessage: String?

    init() {
        status = service.status
    }

    var isEnabled: Bool { status == .enabled }
    var requiresApproval: Bool { status == .requiresApproval }

    func refresh() {
        let current = service.status
        if status != current {
            status = current
            errorMessage = nil
        }
    }

    func setEnabled(_ enabled: Bool) {
        refresh()
        errorMessage = nil
        do {
            if enabled {
                guard !isEnabled, !requiresApproval else { return }
                try service.register()
            } else {
                guard isEnabled || requiresApproval else { return }
                try service.unregister()
            }
            refresh()
        } catch {
            refresh()
            // The system can report a registration error after the user revoked approval.
            // In that case the approval controls explain the actionable state.
            let registered = isEnabled || requiresApproval
            guard registered != enabled else { return }
            errorMessage = "Couldn’t change launch at login. \(error.localizedDescription)"
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
