import SwiftUI
import Darwin

struct TailPeer: Decodable {
    let url: String
    let name: String
    let os: String?
    let available: Bool
}

struct FoundComputer: Identifiable, Equatable {
    let name: String
    let system: String
    let tail: Endpoint?
    let direct: LANAddress?
    let nearby: Bool
    var profile: Computer?
    var id: String { tail?.url.absoluteString ?? direct?.url.absoluteString ?? "" }
    var route: String {
        if nearby && tail != nil { return "LAN + Tailscale" }
        return nearby ? "LAN" : "Tailscale"
    }
}

struct NetworkPeers {
    var own: Endpoint?
    var devices = [FoundComputer]()
    var hasDirectory = false

    static func read() async -> Self {
        // TailRemote already maintains a directory of hosts running its service.
        // Never query or contact every node in the Tailscale network.
        guard let url = LocalCommand.output("/Applications/TailRemote.app/Contents/MacOS/TailRemote", ["url"]),
              let own = try? Endpoint(url) else { return Self() }
        let api = await Signaling(endpoint: own)
        guard let peers = try? await api.peers() else { return Self(own: own) }
        return directory(own: own, peers: peers)
    }

    static func directory(own: Endpoint, peers: [TailPeer]) -> Self {
        return Self(own: own, devices: peers.compactMap { peer in
            guard peer.available, let endpoint = try? Endpoint(peer.url) else { return nil }
            return FoundComputer(name: peer.name, system: peer.os ?? "", tail: endpoint,
                                 direct: nil, nearby: false)
        }, hasDirectory: true)
    }

    func merged(with local: [FoundComputer]) -> [FoundComputer] {
        var index = [String: FoundComputer]()
        // Bonjour entries come last so a matching HTTPS identity retains its LAN badge.
        for entry in devices + local {
            guard !entry.id.isEmpty, own == nil || entry.tail != own else { continue }
            index[entry.id] = entry
        }
        return index.values.sorted { a, b in
            if a.nearby != b.nearby { return a.nearby }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    func listening(with local: [FoundComputer],
                   directRoute: @escaping @Sendable (Endpoint) async -> LANAddress? = { endpoint in
                       guard let host = await Signaling.discoveryStatus(endpoint),
                             host.url.flatMap({ try? Endpoint($0) }) == endpoint else { return nil }
                       return LANAddress.preferred(for: host)
                   },
                   check: @escaping @Sendable (FoundComputer) async -> Bool) async -> [FoundComputer] {
        let candidates = merged(with: local)
        return await withTaskGroup(of: FoundComputer?.self) { group in
            for device in candidates {
                group.addTask {
                    guard !Task.isCancelled, await check(device) else { return nil }
                    guard let tail = device.tail else { return device }
                    // A Bonjour announcement does not establish that Direct Network is listening.
                    var nearby = false
                    if device.nearby, let lan = await directRoute(tail), !Task.isCancelled {
                        nearby = await check(FoundComputer(name: device.name, system: device.system,
                                                           tail: nil, direct: lan, nearby: true))
                    }
                    return FoundComputer(name: device.name, system: device.system,
                                         tail: tail, direct: nil, nearby: nearby)
                }
            }
            var live = [String: FoundComputer]()
            for await device in group { if let device { live[device.id] = device } }
            return candidates.compactMap { live[$0.id] }
        }
    }
}

@MainActor final class Discovery: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    @Published private(set) var computers: [FoundComputer] = []
    @Published private(set) var loading = true
    @Published private(set) var warning = ""
    private var peers = NetworkPeers()
    private var local = [String: FoundComputer]()
    private var services = [String: NetService]()
    private var browser: NetServiceBrowser?
    private var lanError = false
    private var verification: Task<Void, Never>?
    private var reading = false

    func run() async {
        let scanner = NetServiceBrowser()
        browser = scanner
        scanner.delegate = self
        scanner.searchForServices(ofType: "_tailremote._tcp.", inDomain: "local.")
        defer {
            scanner.stop()
            if browser === scanner { stop() }
        }
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
        }
    }

    private func stop() {
        verification?.cancel()
        verification = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services.values { service.delegate = nil; service.stop() }
        services.removeAll()
        local.removeAll()
    }

    func refresh() async {
        guard !reading, let active = browser else { return }
        reading = true
        loading = true
        let value = await NetworkPeers.read()
        reading = false
        guard !Task.isCancelled, browser === active else { return }
        peers = value
        publish()
    }

    private func publish() {
        guard !reading, browser != nil else { return }
        verification?.cancel()
        let nearby = Array(local.values)
        let candidates = Set(peers.merged(with: nearby).map(\.id))
        computers.removeAll { !candidates.contains($0.id) }
        loading = true
        verification = Task { [weak self, peers] in
            let live = await peers.listening(with: nearby) { await Signaling.isListening($0) }
            guard !Task.isCancelled, let self else { return }
            self.computers = live
            self.loading = false
            self.warning = self.lanError ? "Allow Local Network access in System Settings to find nearby computers." :
                (!peers.hasDirectory ? "TailRemote’s peer list is unavailable. Showing nearby computers." : "")
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard browser === self.browser else { return }
        lanError = true
        publish()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        lanError = false
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 6)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        services.removeValue(forKey: service.name)?.stop()
        local.removeValue(forKey: service.name)
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard services[sender.name] === sender, let data = sender.txtRecordData() else { return }
        let record = NetService.dictionary(fromTXTRecord: data)
        func text(_ key: String) -> String? { record[key].flatMap { String(data: $0, encoding: .utf8) } }
        let networks = LocalSubnet.current
        let addresses = (sender.addresses ?? []).compactMap { data -> String? in
            guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            var value = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard value.sin_family == AF_INET else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &value.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
        guard let address = addresses.compactMap({ LANAddress($0, port: sender.port, networks: networks) }).first else { return }
        // Dual-mode hosts advertise their HTTPS identity, NOT their direct port.
        // Never accept a passcode destination from arbitrary TXT fields.
        let tail = text("url").flatMap { try? Endpoint($0) }
        guard tail != nil || (text("url") == nil && text("scheme") == "http") else { return }
        local[sender.name] = FoundComputer(name: text("name") ?? sender.name, system: text("os") ?? "",
            tail: tail, direct: tail == nil ? address : nil, nearby: true)
        publish()
    }
}
