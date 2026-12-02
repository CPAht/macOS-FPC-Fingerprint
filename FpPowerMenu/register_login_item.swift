import Foundation
import ServiceManagement

let identifier = "local.fppower.menu"
let service = SMAppService.loginItem(identifier: identifier)

do {
    switch service.status {
    case .notRegistered:
        try service.register()
        print("registered")
    case .enabled:
        print("already-enabled")
    case .requiresApproval:
        print("requires-approval")
    case .notFound:
        print("not-found")
    @unknown default:
        print("unknown-status")
    }
} catch {
    print("FAILED: \(error.localizedDescription)")
}
