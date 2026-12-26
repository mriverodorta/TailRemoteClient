import SwiftUI
import Darwin
import Network

// Keep UI-only results separate from login, session liveness and audio leases.
actor DiscoveryChecks {
    static let shared = DiscoveryChecks()
    private let monitor: NWPathMonitor?
    init(watchNetwork: Bool = true) { monitor = watchNetwork ? NWPathMonitor() : nil }
    deinit { monitor?.cancel() }
    private var started = false
    private var receivedInitialPath = false
    static let pathChange = Notification.Name("ViewerNetworkChanged")
    private var debounce: Task<Void, Never>?
    private var generation = 0
    private var active = 0
    private var queued = [CheckedContinuation<Void, Never>]()

    private func limited(_ load: @Sendable () async -> Result) async -> Result {
        if active >= 6 { await withCheckedContinuation { queued.append($0) } }
        else { active += 1 }
        defer {
            if queued.isEmpty { active -= 1 }
            else { queued.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return .invalidated }
        return await load()
    }

    private func pathUpdated() {
        Task { await CompanionEndpoint.shared.invalidate() }
        if receivedInitialPath {
            invalidate()
            debounce?.cancel()
            debounce = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                NotificationCenter.default.post(name: DiscoveryChecks.pathChange, object: nil)
            }
        }
        receivedInitialPath = true
    }
    private var networks = [LocalSubnet]()
    private var results = [String: (ContinuousClock.Instant, Task<Result, Never>)]()
    enum Result: Sendable {
        case status(Host?), service(Signaling.Service), directory(NetworkPeers), invalidated
    }

    func invalidate() {
        generation &+= 1
        for (_, task) in results.values { task.cancel() }
        results.removeAll()
    }

    func value(_ key: String, load: @escaping @Sendable () async -> Result) async -> Result {
        if !started, let monitor {
            started = true
            monitor.pathUpdateHandler = { [weak self] _ in Task { await self?.pathUpdated() } }
            monitor.start(queue: DispatchQueue(label: "viewer.discovery.path"))
        }
        let current = LocalSubnet.current
        if networks != current { invalidate(); networks = current }
        let now = ContinuousClock.now
        let epoch = generation
        let task: Task<Result, Never>
        if let (expires, cached) = results[key], expires > now {
            task = cached
        } else {
            if results.count >= 128 { results = results.filter { $0.value.0 > now } }
            task = Task { await limited(load) }
            results[key] = (now + .seconds(6), task)
        }
        let result = await task.value
        guard generation == epoch, !Task.isCancelled, results[key]?.1 == task else { return .invalidated }
        return result
    }

    func status(_ endpoint: Endpoint) async -> Host? {
        let result = await value("status:" + endpoint.url.absoluteString) {
            .status(await Signaling.discoveryStatus(endpoint))
        }
        guard case .status(let host) = result else { return nil }
        return host
    }

    func service(_ device: FoundComputer) async -> Signaling.Service {
        let result = await value("device:" + device.id) { .service(await Signaling.probe(device)) }
        guard case .service(let service) = result else { return .unavailable }
        return service
    }

    func directory(force: Bool = false) async -> NetworkPeers {
        if force { results.removeValue(forKey: "directory")?.1.cancel() }
        let result = await value("directory") { .directory(await NetworkPeers.read(force: force)) }
        guard case .directory(let peers) = result else { return NetworkPeers() }
        return peers
    }
}

struct TailPeer: Decodable, Equatable {
    let url: String
    let name: String
    let os: String?
    let available: Bool
    var id, deviceType, networkPath, lastSeen: String?
    var viewing, canWake: Bool?
    var latencyMs: Int?

    var wakeID: String? {
        guard !available, canWake == true, let id,
              id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{1,127}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    var summary: String {
        var fields = [String]()
        if let type = deviceType, ["desktop","laptop","phone","tablet"].contains(type) { fields.append(type.capitalized) }
        if available {
            if let latencyMs, (0...60000).contains(latencyMs) { fields.append("Discovery \(latencyMs) ms") }
            if let path = EncoderStats(networkPath: networkPath).route { fields.append(path) }
            if viewing == true { fields.append("Viewing from this Mac") }
        } else {
            if let lastSeen {
                let normalized = lastSeen.replacingOccurrences(of: #"\.[0-9]+"#, with: "", options: .regularExpression)
                if let date = ISO8601DateFormatter().date(from: normalized), date.timeIntervalSince1970 > 0 {
                    fields.append("Last seen " + date.formatted(date: .abbreviated, time: .shortened))
                }
            }
            if wakeID != nil { fields.append("Wake available") }
        }
        return fields.joined(separator: " · ")
    }
}

extension TailPeer {
    private enum Key: String, CodingKey { case url, name, os, available, id, deviceType, networkPath, lastSeen, viewing, canWake, latencyMs }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        url = try c.decode(String.self, forKey: .url)
        name = try c.decode(String.self, forKey: .name)
        available = try c.decode(Bool.self, forKey: .available)
        os = try? c.decode(String.self, forKey: .os)
        id = try? c.decode(String.self, forKey: .id)
        deviceType = try? c.decode(String.self, forKey: .deviceType)
        networkPath = try? c.decode(String.self, forKey: .networkPath)
        lastSeen = try? c.decode(String.self, forKey: .lastSeen)
        viewing = try? c.decode(Bool.self, forKey: .viewing)
        canWake = try? c.decode(Bool.self, forKey: .canWake)
        latencyMs = try? c.decode(Int.self, forKey: .latencyMs)
    }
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
    var details = [String: TailPeer]()

    func metadata(_ endpoint: Endpoint?) -> TailPeer? {
        endpoint.flatMap { details[$0.url.absoluteString] }
    }

    static func wake(_ endpoint: Endpoint, expected: String) async throws -> String {
        let directory = await read(force: true)
        guard !Task.isCancelled, let id = directory.metadata(endpoint)?.wakeID, id == expected else {
            throw ViewerError("The computer changed or is no longer eligible for wake.")
        }
        // The local host chooses the adapter or a relay. Never use a fuzzy device name.
        guard let output = LocalCommand.output("/Applications/TailRemote.app/Contents/MacOS/TailRemote",
                                               ["wake", id], timeout: 15),
              output.hasPrefix("Wake packet sent via "), let end = output.range(of: " (", options: .backwards) else {
            throw ViewerError("Wake delivery unconfirmed. Check the saved computer before retrying.")
        }
        return String(output[..<end.lowerBound].prefix(120)) + ". Waiting for the computer to respond."
    }

    static func read(force: Bool = false) async -> Self {
        // TailRemote already maintains a directory of hosts running its service.
        // Never query or contact every node in the Tailscale network.
        guard let url = LocalCommand.output("/Applications/TailRemote.app/Contents/MacOS/TailRemote", ["url"]),
              let own = try? Endpoint(url) else { return Self() }
        let api = await Signaling(endpoint: own)
        guard let peers = try? await api.peers(force: force) else { return Self(own: own) }
        return directory(own: own, peers: peers)
    }

    static func directory(own: Endpoint, peers: [TailPeer]) -> Self {
        let byURL = Dictionary(grouping: peers, by: { (try? Endpoint($0.url))?.url.absoluteString ?? "" })
        let metadata = byURL.compactMapValues { $0.count == 1 ? $0.first : nil }
        return Self(own: own, devices: peers.compactMap { peer in
            guard peer.available, let endpoint = try? Endpoint(peer.url) else { return nil }
            return FoundComputer(name: peer.name, system: peer.os ?? "", tail: endpoint,
                                 direct: nil, nearby: false)
        }, hasDirectory: true, details: metadata)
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
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    func listening(with local: [FoundComputer],
                   directRoute: @escaping @Sendable (Endpoint) async -> LANAddress? = { endpoint in
                       guard let host = await DiscoveryChecks.shared.status(endpoint),
                             host.url.flatMap({ try? Endpoint($0) }) == endpoint else { return nil }
                       return LANAddress.preferred(for: host)
                   },
                   progress: (@MainActor @Sendable ([FoundComputer]) -> Void)? = nil,
                   check: @escaping @Sendable (FoundComputer) async -> Bool) async -> [FoundComputer] {
        let candidates = merged(with: local)
        return await withTaskGroup(of: FoundComputer?.self) { group in
            var remaining = candidates.makeIterator()
            func enqueue(_ device: FoundComputer) {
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
            for _ in 0..<6 { if let device = remaining.next() { enqueue(device) } }
            var live = [String: FoundComputer]()
            var nextPublish = ContinuousClock.now
            var published = 0
            while let response = await group.next() {
                if Task.isCancelled { group.cancelAll(); return [] }
                if let device = response {
                    live[device.id] = device
                    if ContinuousClock.now >= nextPublish {
                        await progress?(candidates.compactMap { live[$0.id] })
                        nextPublish = .now + .milliseconds(75)
                        published = live.count
                    }
                }
                if let device = remaining.next() { enqueue(device) }
            }
            let final = candidates.compactMap { live[$0.id] }
            if published != live.count { await progress?(final) }
            return final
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
        stop()
        reading = false
        computers.removeAll()
        peers = NetworkPeers()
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

    func metadata(_ item: FoundComputer) -> String? {
        peers.metadata(item.tail)?.summary
    }

    func refresh(force: Bool = false) async {
        guard !reading, let active = browser else { return }
        reading = true
        loading = true
        let value = await DiscoveryChecks.shared.directory(force: force)
        guard browser === active else { return }
        reading = false
        guard !Task.isCancelled else { return }
        peers = value
        publish()
    }

    private func publish() {
        guard !reading, browser != nil else { return }
        verification?.cancel()
        let nearby = Array(local.values)
        let ordered = peers.merged(with: nearby)
        let candidates = Set(ordered.map(\.id))
        computers.removeAll { !candidates.contains($0.id) }
        loading = true
        verification = Task { [weak self, peers] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let live = await peers.listening(with: nearby, progress: { [weak self] partial in
                guard !Task.isCancelled, let self else { return }
                let confirmed = Dictionary(uniqueKeysWithValues: partial.map { ($0.id, $0) })
                let prior = Dictionary(uniqueKeysWithValues: self.computers.map { ($0.id, $0) })
                self.computers = ordered.compactMap { confirmed[$0.id] ?? prior[$0.id] }
            }) { device in
                let service = await DiscoveryChecks.shared.service(device)
                // A local candidate comes from TailRemote Bonjour or verified HTTPS status.
                return service == .confirmed || (service == .needsEvidence && device.direct != nil && device.nearby)
            }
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
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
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
