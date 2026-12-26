@testable import TailRoveCore
import Foundation

func checkDiscovery() async throws {
    let mine = try Endpoint("mine.example.ts.net")
    let tail = try Endpoint("studio.example.ts.net")
    let other = try Endpoint("second.example.ts.net")
    let subnet = LocalSubnet(interface: "en0", address: 0x0a000001, mask: 0xffffff00)
    let networks = [subnet]
    func candidate(_ ip: String, _ port: Int = 7444) -> LANAddress? {
        LANAddress(ip, port: port, networks: networks)
    }
    guard let lan = candidate("10.0.0.2"), candidate("10.0.0.2", 0) == nil,
          candidate("10.0.0.2", 65536) == nil else { throw ViewerError("Private LAN validation failed") }
    for invalid in ["10.0.0.0", "10.0.0.255", "10.0.0.1", "10.0.1.1", "127.0.0.1", "100.64.0.1",
                    "203.0.113.7", "bad.example", "10.0.0.2\u{0}.example", "10.0.0.2/path"] {
        if candidate(invalid) != nil { throw ViewerError("Unsafe LAN address accepted") }
    }
    let origin = lan.url.absoluteString
    let token = "Ab2Xy9"
    for value in [token, " \(token)\n", "\(origin)/t/\(token)", "\n\(origin)/t/\(token)/  "] {
        guard try lan.pairingPasscode(from: value) == token else { throw ViewerError("LAN token changed") }
    }
    guard let custom = candidate(lan.ip, 8999),
          try custom.pairingPasscode(from: "\(custom.url)/t/a-B_23") == "a-B_23" else {
        throw ViewerError("Custom port link rejected")
    }
    for invalid in ["", "  ", origin, "\(origin)/t/", "\(origin)/t//", "\(origin)/other/\(token)",
                    "\(origin)/t/\(token)/extra", "\(origin)/t/\(token)?next=1", "\(origin)/t/\(token)#more",
                    "\(origin)/t/a%2Fb", "\(origin)/t/\(token)\nother", "\(custom.url)/t/\(token)",
                    "http://10.0.0.3:7444/t/\(token)", "http://user@10.0.0.2:7444/t/\(token)",
                    "https://10.0.0.2:7444/t/\(token)", "http://example.org:7444/t/\(token)"] {
        do {
            _ = try lan.pairingPasscode(from: invalid)
        } catch {
            guard !error.message.contains(token) else { throw ViewerError("LAN error disclosed a token") }
            continue
        }
        throw ViewerError("Invalid LAN pairing input accepted")
    }
    print("Direct Network links, plain passcodes, address binding and private error messages passed")
    let config = Data(#"{"direct":{"enabled":true,"listening":true,"port":7444,"addresses":[{"address":"10.0.0.2"}]},"lan":[{"ip":"10.0.0.2"}],"displays":[]}"#.utf8)
    var host = try JSONDecoder().decode(Host.self, from: config)
    guard LANAddress.preferred(for: host, networks: networks) == lan,
          LANAddress.preferred(for: host, networks: []) == nil else { throw ViewerError("LAN preference failed") }
    let legacy = Data(#"{"id":7,"name":"Studio","address":"https://studio.example.ts.net:7443"}"#.utf8)
    let original = try JSONDecoder().decode(Computer.self, from: legacy)
    host.lan = [.init(ip: lan.ip, mac: "02:01:00:03:0b:0c")]
    let neighbor = "? (10.0.0.2) at 2:1:0:3:b:c on en0 ifscope [ethernet]"
    guard original.lanAddress == nil,
          let (updated, destination) = original.verified(with: host, networks: networks),
          destination == lan, updated.id == original.id, updated.tail == tail,
          updated.lanAddress == lan.url.absoluteString,
          updated.matchesNeighbor(neighbor, address: lan),
          !updated.matchesNeighbor(neighbor.replacingOccurrences(of: "b:c", with: "b:d"), address: lan),
          !updated.matchesNeighbor(neighbor.replacingOccurrences(of: "en0", with: "en1"), address: lan),
          !updated.matchesNeighbor("incomplete", address: lan),
          updated.verified(with: host, networks: []) == nil,
          try JSONDecoder().decode(Computer.self, from: JSONEncoder().encode(updated)) == updated,
          try Computer.localURL(" 10.0.0.2 ") == updated.lanAddress,
          try Computer.localURL("http://10.0.0.2:8444/") == "http://10.0.0.2:8444",
          try Computer.localURL("") == nil else { throw ViewerError("Saved route upgrade failed") }
    for bad in ["http://", "/", "http://user@10.0.0.2", "10.0.0.2:0", "10.0.0.2:65536", "10.0.0.2:",
                "10.0.0.2:7444:x", "10.0.0.2/path", "10.0.0.2?token", "203.0.113.7", "127.0.0.1",
                "100.64.0.1", "https://10.0.0.2", "10.0.0.2#fragment"] {
        if (try? Computer.localURL(bad)) != nil { throw ViewerError("Invalid saved LAN route accepted") }
    }
    let manual = updated.edited(name: "Studio", address: updated.address, local: "http://10.0.0.3:7444")
    let replaced = updated.edited(name: "Studio", address: other.url.absoluteString, local: updated.lanAddress)
    guard manual.fingerprint == nil, replaced.fingerprint == nil,
          manual.verified(with: host, networks: networks) == nil else {
        throw ViewerError("Edited address retained a different endpoint's trust")
    }
    host.url = tail.url.absoluteString
    host.lan = [.init(ip: "10.0.0.3", mac: "02:01:00:03:0b:0c")]
    host.direct = .init(enabled: true, listening: true, port: 7444, addresses: [.init(address: "10.0.0.3")])
    guard updated.verified(with: host, networks: networks)?.0.lanAddress == manual.lanAddress,
          manual.verified(with: host, networks: networks)?.1.ip == "10.0.0.3",
          replaced.verified(with: host, networks: networks) == nil else {
        throw ViewerError("DHCP refresh or Tailscale identity check failed")
    }
    print("Saved route migration, validation, host and interface checks, manual overrides and DHCP refresh passed")
    host = try JSONDecoder().decode(Host.self, from: config)
    host.lan = [.init(ip: "10.0.0.3")]
    guard LANAddress.preferred(for: host, networks: networks) == nil else {
        throw ViewerError("Address mismatch did not fall back to Tailscale")
    }
    host.lan = [.init(ip: lan.ip)]
    host.direct = nil
    guard LANAddress.preferred(for: host, networks: networks) == nil else { throw ViewerError("Disabled LAN selected") }
    func local(_ endpoint: Endpoint?) -> FoundComputer {
        FoundComputer(name: "Studio", system: "macOS", tail: endpoint, direct: endpoint == nil ? lan : nil,
                      nearby: true)
    }
    let localOnly = Computer(id: 8, name: "Studio", address: "", lanAddress: lan.url.absoluteString)
    let savedLAN = localOnly.destination(networks: networks)
    let savedDual = updated.destination(networks: networks)
    let alias = original.edited(name: "Other label", address: original.address, local: nil)
    guard localOnly.matches(local(nil)), !localOnly.matches(local(tail)),
          updated.matches(local(tail)), !updated.matches(local(nil)), !updated.matches(local(other)),
          savedLAN.tail == nil, savedLAN.direct == lan, savedLAN.profile == localOnly,
          localOnly.destination(networks: []).direct == nil,
          savedDual.tail == tail, savedDual.direct == nil, savedDual.profile == updated,
          updated.sameEntry(as: original), !updated.sameEntry(as: alias),
          !updated.sameEntry(as: manual), !updated.sameEntry(as: localOnly) else {
        throw ViewerError("Discovery saving or saved computer routing failed")
    }
    print("LAN-only and dual-route destinations, discovery matching, aliases and duplicate checks passed")
    try await checkAvailability(updated, localOnly, lan, networks, config, neighbor)
    func peer(_ endpoint: Endpoint, available: Bool) -> TailPeer {
        TailPeer(url: endpoint.url.absoluteString, name: "Studio", os: "macOS", available: available)
    }
    let stale = try Endpoint("stale.example.ts.net")
    let peers = NetworkPeers.directory(own: mine, peers: [
        peer(tail, available: true), peer(mine, available: true), peer(other, available: false),
        peer(stale, available: true)
    ])
    let nearby = [local(mine), local(try Endpoint("STUDIO.example.ts.net:7443")), local(nil)]
    let entries = await peers.listening(with: nearby, directRoute: { _ in lan }) { $0.tail != stale }
    let noDirect = await peers.listening(with: nearby, directRoute: { _ in lan }) {
        $0.tail == tail
    }
    guard noDirect.count == 1, noDirect.first?.route == "Tailscale" else {
        throw ViewerError("Bonjour advertised a stopped LAN listener")
    }
    guard entries.count == 2, entries.filter({ $0.tail == tail }).count == 1,
          entries.first(where: { $0.tail == tail })?.route == "LAN + Tailscale",
          entries.contains(where: { $0.route == "LAN" && $0.direct == lan }),
          peers.merged(with: []).allSatisfy({ $0.route == "Tailscale" }) else {
        throw ViewerError("Unavailable, duplicate or non-listening computers appeared in Discover")
    }
    let stopped = await peers.listening(with: nearby) { _ in false }
    let service = Data(#"{"service":"tailremote","name":"Studio"}"#.utf8)
    let challenge = Data(#"{"authRequired":true}"#.utf8)
    guard stopped.isEmpty,
          Signaling.service(service, status: 200, direct: false) == .confirmed,
          Signaling.service(service, status: 302, direct: false) == .unavailable,
          Signaling.service(Data(#"{"service":"other"}"#.utf8), status: 200, direct: false) == .unavailable,
          Signaling.service(Data(), status: 401, direct: true) == .unavailable,
          Signaling.service(challenge, status: 401, direct: false) == .unavailable,
          Signaling.service(challenge, status: 401, direct: true) == .needsEvidence else {
        throw ViewerError("Invalid TailRemote service detection")
    }
    let pair = LANPair(address: lan, tail: tail, networkID: "network A")
    guard pair.id != LANPair(address: lan, tail: other, networkID: "network A").id,
          pair.id != LANPair(address: lan, tail: tail, networkID: "network B").id,
          LANPair(address: lan, tail: tail, networkID: nil).savedPasscode() == nil else {
        throw ViewerError("LAN trust was shared across different computers or networks")
    }
    print("TailRemote-only discovery, stopped listeners, service identity, self filtering, duplicate names, paired LAN scope and Tailscale fallback passed")
}

private func checkAvailability(_ dual: Computer, _ local: Computer, _ lan: LANAddress,
                               _ networks: [LocalSubnet], _ data: Data, _ neighbor: String) async throws {
    let host = try JSONDecoder().decode(Host.self, from: data)
    func check(_ profile: Computer, _ response: Host?, _ listening: Bool, _ expected: ComputerAvailability,
               attached: Bool = true, correctNeighbor: Bool = true) async throws {
        var probes = [FoundComputer]()
        let result = await profile.availability(networks: attached ? networks : [], status: { endpoint in
            precondition(profile.tail == endpoint)
            return response
        }, listening: { device in
            probes.append(device)
            return listening ? .confirmed : .unavailable
        }, neighbor: { _ in correctNeighbor ? neighbor : "unknown" })
        guard result == expected, result.online == (expected != .offline),
              probes.allSatisfy({ $0.tail == nil && $0.direct == lan }),
              attached || probes.isEmpty else {
            throw ViewerError("Expected \(expected.rawValue), got \(result.rawValue) for a saved computer")
        }
    }
    try await check(dual, host, true, .both)
    try await check(dual, host, false, .tail)
    try await check(dual, host, true, .tail, attached: false)
    try await check(dual, nil, true, .lan)
    try await check(dual, nil, true, .offline, correctNeighbor: false)
    try await check(dual, nil, false, .offline)
    try await check(dual, nil, true, .offline, attached: false)
    let challenged = await local.availability(networks: networks, status: { _ in nil },
                                              listening: { _ in .needsEvidence })
    guard challenged == .unverified, !challenged.online else {
        throw ViewerError("An anonymous LAN challenge appeared online")
    }
    try await check(local, nil, true, .lan)
    try await check(local, nil, false, .offline)
    try await check(local, nil, true, .offline, attached: false)
    var disabled = host
    disabled.direct = nil
    try await check(dual, disabled, true, .tail)
    var wrong = host
    wrong.url = "https://other.example.ts.net:7443"
    try await check(dual, wrong, true, .offline)
    print("Sidebar LAN, Tail, dual, offline, moved network, disabled listener and mismatched host checks passed")
}
