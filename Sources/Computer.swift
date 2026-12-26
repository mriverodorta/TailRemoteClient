import TailRoveCore
import Foundation
import CryptoKit

enum ComputerAvailability: String {
    case checking = "Checking…"
    case offline = "Offline"
    case unverified = "Unverified"
    case lan = "LAN"
    case tail = "Tail"
    case both = "LAN + Tail"

    var online: Bool { self != .checking && self != .offline && self != .unverified }
    var description: String {
        switch self {
        case .both: return "Online via LAN and Tailscale"
        case .unverified: return "Pair to verify the LAN service"
        case .tail: return "Online via Tailscale"
        case .lan: return "Online via LAN"
        default: return rawValue
        }
    }
}

// Keep the original address and ID when updating existing saved computers.
struct Computer: Codable, Identifiable, Equatable {
    let id: Int
    var name: String
    var address: String
    var lanAddress: String?
    var manualLAN: Bool?
    private(set) var fingerprint: String?

    var tail: Endpoint? { try? Endpoint(address) }
    var pairingDestination: String? { tail?.url.absoluteString ?? lanAddress }

    static func library(_ data: Data) -> [Self]? {
        if data.isEmpty { return [] }
        guard let list = try? JSONDecoder().decode([Self].self, from: data),
              list.allSatisfy({ $0.id > 0 && $0.id < Int.max }),
              Set(list.map(\.id)).count == list.count else { return nil }
        return list
    }

    func sameEntry(as other: Computer) -> Bool {
        guard name.localizedCaseInsensitiveCompare(other.name) == .orderedSame,
              address == other.address else { return false }
        if !address.isEmpty && other.lanAddress == nil { return true }
        return lanAddress == other.lanAddress
    }

    func matches(_ device: FoundComputer) -> Bool {
        if let endpoint = device.tail { return tail == endpoint }
        guard let direct = device.direct else { return false }
        return address.isEmpty && lanAddress == direct.url.absoluteString
    }

    func localListener(networks: [LocalSubnet] = LocalSubnet.current) -> LANAddress? {
        guard let lanAddress, let url = URL(string: lanAddress),
              let ip = url.host, let port = url.port,
              let lan = LANAddress(ip, port: port, networks: networks),
              lan.url.absoluteString == lanAddress else { return nil }
        return lan
    }

    func destination(networks: [LocalSubnet] = LocalSubnet.current) -> FoundComputer {
        // Dual-route profiles must pass the paired or HTTPS checks in Session.
        let direct = address.isEmpty ? localListener(networks: networks) : nil
        return FoundComputer(name: name, system: "", tail: tail, direct: direct,
                             nearby: direct != nil, profile: self)
    }

    // Allow editing away from home. Check the active subnet separately at connection time.
    static func localURL(_ input: String) throws -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let raw = text.hasPrefix("http://") ? String(text.dropFirst(7)) : text
        let parts = (raw.hasSuffix("/") ? String(raw.dropLast()) : raw)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first else { throw ViewerError("Enter a private IPv4 address.") }
        let ip = String(first)
        let port = parts.count == 1 ? 7444 : Int(parts[1])
        guard parts.count <= 2, let number = LocalSubnet.number(ip), LocalSubnet.isPrivate(number),
              let port, (1024...65535).contains(port), parts.count == 1 || String(port) == parts[1] else {
            throw ViewerError("Enter a private IPv4 address and optional port from 1024 to 65535.")
        }
        return "http://\(ip):\(port)"
    }

    func edited(name: String, address: String, local: String?) -> Self {
        var copy = self
        copy.name = name
        if address != self.address || local != lanAddress {
            copy.address = address
            copy.lanAddress = local
            copy.manualLAN = local != nil
            copy.fingerprint = nil
        }
        return copy
    }

    // Only HTTPS status may introduce a new destination for a Tailscale-bound secret.
    func verified(with host: Host, networks: [LocalSubnet] = LocalSubnet.current) -> (Self, LANAddress)? {
        guard let tail else { return nil }
        if let url = host.url, !url.isEmpty, (try? Endpoint(url)) != tail { return nil }
        guard let lan = LANAddress.preferred(for: host, matching: manualLAN == true ? lanAddress : nil,
                                             networks: networks) else { return nil }
        var copy = self
        copy.lanAddress = lan.url.absoluteString
        let mac = host.lan?.first { $0.ip == lan.ip }?.mac
        copy.fingerprint = mac.flatMap { copy.identity($0) }
        return (copy, lan)
    }

    private func identity(_ hardware: String) -> String? {
        let parts = hardware.split(separator: ":", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        guard parts.count == 6, bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }),
              let lanAddress else { return nil }
        let data = Data((address + "|" + lanAddress + "|").utf8) + Data(bytes)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func matchesNeighbor(_ output: String, address: LANAddress) -> Bool {
        let fields = output.split(whereSeparator: { $0.isWhitespace })
        guard let fingerprint, lanAddress == address.url.absoluteString, fields.count >= 6,
              fields[1] == "(\(address.ip))", fields[2] == "at", fields[4] == "on",
              fields[5] == address.subnet.interface else { return false }
        return identity(String(fields[3])) == fingerprint
    }

    // Availability describes responding services, not pairing or authentication.
    // No passcode lookup, login, or WebRTC offer runs in the background.
    func lanDetail(_ state: ComputerAvailability) async -> String {
        switch state {
        case .offline, .tail: return "LAN unavailable"
        case .unverified: return "LAN responding · Pairing needed"
        case .checking: return "Checking LAN…"
        case .lan, .both:
            guard let address = localListener(), let pair = await LANPair.resolve(address, tail: tail),
                  pair.networkID != nil else { return "LAN responding · Check trusted network" }
            if !LANPasscodes.local.hasRecord(pair) { return "LAN responding · Pairing needed" }
            if tail != nil && fingerprint == nil { return "LAN responding · Needs Tailscale verification" }
            return "LAN responding · Pairing saved"
        }
    }

    func availability() async -> ComputerAvailability {
        await availability(networks: LocalSubnet.current,
                           status: { await DiscoveryChecks.shared.status($0) },
                           listening: { await DiscoveryChecks.shared.service($0) })
    }

    func availability(
        networks: [LocalSubnet],
        status: (Endpoint) async -> Host?,
        listening: (FoundComputer) async -> Signaling.Service,
        neighbor: (String) -> String? = { LocalCommand.output("/usr/sbin/arp", ["-n", $0]) }
    ) async -> ComputerAvailability {
        func responds(_ lan: LANAddress) async -> Signaling.Service {
            guard !Task.isCancelled else { return .unavailable }
            return await listening(FoundComputer(name: name, system: "", tail: nil, direct: lan, nearby: true))
        }

        if let tail, let host = await status(tail) {
            guard host.sameDevice != true else { return .offline }
            if let url = host.url, !url.isEmpty, (try? Endpoint(url)) != tail { return .offline }
            guard let (_, lan) = verified(with: host, networks: networks),
                  await responds(lan) != .unavailable else { return .tail }
            return .both
        }

        // If HTTPS is down, only attribute a cached dual-route address to
        // this computer when the saved interface fingerprint still matches.
        guard address.isEmpty || fingerprint != nil,
              let lan = localListener(networks: networks) else { return .offline }
        let service = await responds(lan)
        guard service != .unavailable else { return .offline }
        if address.isEmpty {
            if service == .confirmed { return .lan }
            guard let pair = await LANPair.resolve(lan, tail: nil),
                  pair.networkID != nil, LANPasscodes.local.hasRecord(pair) else { return .unverified }
            return .lan
        }
        guard !Task.isCancelled, let entry = neighbor(lan.ip),
              matchesNeighbor(entry, address: lan) else { return .offline }
        return .lan
    }

    // Check the gateway-scoped pairing, listener and neighbor before sending a
    // saved code. A DHCP reassignment or unavailable ARP data forces fresh HTTPS.
    func pairedRoute() async -> (LANPair, String)? {
        guard let tail, fingerprint != nil, let lan = localListener(),
              let pair = await LANPair.resolve(lan, tail: tail),
              let code = pair.savedPasscode(), !Task.isCancelled,
              await Signaling.isListening(FoundComputer(name: name, system: "", tail: nil, direct: lan, nearby: true)),
              let neighbor = LocalCommand.output("/usr/sbin/arp", ["-n", lan.ip]),
              matchesNeighbor(neighbor, address: lan) else { return nil }
        return (pair, code)
    }
}
