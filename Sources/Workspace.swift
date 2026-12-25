import Foundation

// The companion already approves a single Tailscale peer. Requests travel as
// capability probes so earlier clients cannot mistake them for speaker commands.
enum WorkspaceAction: String, Codable {
    case start, resume, save, discard
    var opening: Bool { self == .start || self == .resume }
}

extension AudioLease {
    func authorizesWorkspace(_ host: Host) -> Bool {
        workspace != nil && drag == nil && layout == true && probe && grab && origins == nil &&
        matches(host) && host.displays.count == 2 &&
        host.displays.filter { $0.kind == .physical }.count == 1 &&
        host.displays.contains { $0.id == "virtual" && $0.isVirtual == true }
    }
}

extension AudioLink {
    static func workspace(_ action: WorkspaceAction, peer: Endpoint, session: String) async -> Bool {
        guard let link = try? await make(peer: peer, listening: false) else { return false }
        var request = AudioLease(sessionID: session, grab: true, probe: true)
        request.layout = true
        request.workspace = action
        return await link.confirm(request)
    }
}
