import TailRoveCore
import Foundation

// The companion already approves a single Tailscale peer. Requests travel as
// capability probes so earlier clients cannot mistake them for speaker commands.
enum WorkspaceAction: String, Codable {
    case start, resume, adopt, save, discard
    var opening: Bool { self == .start || self == .resume || self == .adopt }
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

// Retain old grants only for the previously approved Mac. A peer change
// always starts with empty permissions, including multi-stream audio.
struct CompanionPermissions: Equatable {
    var peer: String
    var audio = false
    var group = false
    var windows = false
    var layout = false
    var listening: Bool { !peer.isEmpty && (audio || windows || layout) }

    init(peer: String) { self.peer = peer }

    init(store: UserDefaults = .standard) {
        let approved = store.string(forKey: "approvedViewer")
        peer = approved ?? store.string(forKey: "allowedAudioViewer") ?? ""
        guard !peer.isEmpty else { return }
        audio = store.string(forKey: "allowedAudioViewer") == peer
        layout = store.string(forKey: "allowedLayoutViewer") == peer
        windows = approved == nil ? audio && store.bool(forKey: "manageHostWindows") :
            store.string(forKey: "allowedWindowViewer") == peer
        group = audio && store.string(forKey: "allowedGroupAudioViewer") == peer
    }

    func save(store: UserDefaults = .standard) {
        store.set(peer, forKey: "approvedViewer")
        store.set(audio ? peer : "", forKey: "allowedAudioViewer")
        store.set(layout ? peer : "", forKey: "allowedLayoutViewer")
        store.set(windows ? peer : "", forKey: "allowedWindowViewer")
        store.set(audio && group ? peer : "", forKey: "allowedGroupAudioViewer")
    }
}

actor CompanionEndpoint {
    static let shared = CompanionEndpoint()
    private var cached: Endpoint?
    private var expiry = Date.distantPast
    private var lookup: Task<Endpoint?, Never>?
    private(set) var generation = UUID()

    func invalidate() {
        lookup = nil
        expiry = .distantPast
        generation = UUID()
    }

    func resolve() async throws -> Endpoint {
        if expiry <= Date() {
            let token = generation
            let pending = lookup ?? Task.detached(priority: .utility) { () -> Endpoint? in
                guard let text = LocalCommand.output("/Applications/TailRemote.app/Contents/MacOS/TailRemote", ["url"])
                else { return nil }
                return try? Endpoint(text)
            }
            lookup = pending
            let result = await pending.value
            guard token == generation else { throw CancellationError() }
            cached = result
            lookup = nil
            expiry = Date().addingTimeInterval(result == nil ? 3 : 30)
        }
        try Task.checkCancellation()
        guard let cached else { throw ViewerError("Check the local TailRemote app and its Tailscale address.") }
        return cached
    }
}

// Hints only. A capability response is never proof of ownership. The host
// independently checks permissions and active sessions on every action.
struct CompanionFeatures: Codable, Equatable {
    var layout: Bool
    var workspace: Bool
    var accessibility: Bool
    var modern = true
}

@MainActor final class CompanionCheck {
    let peer: Endpoint
    let session: String
    private var cached: (UUID, ContinuousClock.Instant, Task<CompanionFeatures?, Never>)?

    init(peer: Endpoint, session: String) {
        self.peer = peer
        self.session = session
    }

    func features() async -> CompanionFeatures? {
        let route = await CompanionEndpoint.shared.generation
        if let cached, cached.0 == route, ContinuousClock.now < cached.1 {
            return await cached.2.value
        }
        let pending = Task { [peer, session] in await AudioLink.inspect(peer: peer, session: session) }
        let expiry = ContinuousClock.now + .seconds(2)
        cached = (route, expiry, pending)
        let features = await pending.value
        if cached?.1 == expiry && features != nil { cached = (route, .now + .seconds(8), pending) }
        return features
    }

    func workspace(_ action: WorkspaceAction) async -> Bool {
        var action = action
        if action.opening {
            guard let access = await features(), access.workspace && access.accessibility else { return false }
            if action == .adopt && !access.modern { action = .start }
        }
        return await AudioLink.workspace(action, peer: peer, session: session)
    }

}
