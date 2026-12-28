import Foundation
import RecallKit
import RecallServer

struct VisualRegisteredTrust: VisualTrust {
    let relay: VisualCodeIdentity?
    let registrations: VisualRegistrations
    var ignoresGrants = false

    func owner(of registration: UUID) -> String? {
        registrations.owner(of: registration)?.rawValue
    }

    func permission(for recipient: VisualRecipient) -> VisualPermission? {
        guard let kind = VisualClientKind(rawValue: recipient.client.kind),
            let saved = try? registrations.registration(for: kind),
            saved.id == recipient.registration
        else { return nil }
        guard !ignoresGrants, let grant = saved.fullAccess else { return .review }
        let host = recipient.client.launcher
        guard grant.team == host.team, grant.identifier == host.identifier else { return nil }
        return .full(grant.id)
    }
}
