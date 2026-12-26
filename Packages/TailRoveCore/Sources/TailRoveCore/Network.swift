import Foundation
import Darwin

// Only directly attached private IPv4 subnets qualify. VPNs, Tailscale,
// loopback, public addresses and links to this Mac never receive a passcode.
public struct LocalSubnet: Equatable, Sendable {
    public init(interface: String, address: UInt32, mask: UInt32) {
        self.interface = interface
        self.address = address
        self.mask = mask
    }
    public let interface: String
    public let address, mask: UInt32

    public static func number(_ value: String) -> UInt32? {
        var address = in_addr()
        guard !value.utf8.contains(0), inet_pton(AF_INET, value, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    public static var current: [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result = [Self]()
        var cursor = first
        while let item = cursor {
            cursor = item.pointee.ifa_next
            let entry = item.pointee
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, let ip = entry.ifa_addr,
                  ip.pointee.sa_family == AF_INET, let mask = entry.ifa_netmask else { continue }
            func read(_ value: UnsafePointer<sockaddr>) -> UInt32 {
                value.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            result.append(Self(interface: name, address: read(ip), mask: read(mask)))
        }
        return result
    }

    public static func isPrivate(_ host: UInt32) -> Bool {
        host >> 24 == 10 || host >> 20 == 0xac1 || host >> 16 == 0xc0a8
    }

    public func contains(_ host: UInt32) -> Bool {
        return Self.isPrivate(host) && mask != 0 && (address & mask) == (host & mask) &&
            host != address && host & ~mask != 0 && host & ~mask != ~mask
    }

}

public enum MediaPath: Sendable {
    public static func classify(_ address: String, networks: [LocalSubnet] = LocalSubnet.current) -> String? {
        if address.lowercased().hasPrefix("fd7a:115c:a1e0:") { return "Tail" }
        guard let ip = LocalSubnet.number(address) else { return nil }
        if ip >> 22 == 0x191 { return "Tail" }
        return networks.contains(where: { $0.contains(ip) }) ? "LAN" : nil
    }

    // Restrict both the offer sent to the host and its answer to overlay candidates.
    public static func tailOnly(_ sdp: String) throws -> String {
        let eol = sdp.contains("\r\n") ? "\r\n" : "\n"
        var found = false
        let lines = sdp.components(separatedBy: eol).filter { line in
            guard line.hasPrefix("a=candidate:") else { return true }
            let parts = line.split(separator: " ")
            guard parts.count >= 8, classify(String(parts[4]), networks: []) == "Tail" else { return false }
            found = true
            return true
        }
        guard found else { throw ViewerError("No Tailscale media route. Check Tailscale on both devices.") }
        return lines.joined(separator: eol)
    }
}

public struct LANAddress: Equatable, Sendable {
    public let ip: String
    public let port: Int
    public let subnet: LocalSubnet
    public var url: URL { URL(string: "http://\(ip):\(port)")! }

    public init?(_ ip: String, port: Int, networks: [LocalSubnet] = LocalSubnet.current) {
        guard (1024...65535).contains(port), let number = LocalSubnet.number(ip),
              !networks.contains(where: { $0.address == number }),
              let subnet = networks.first(where: { $0.contains(number) }) else { return nil }
        self.ip = ip
        self.port = port
        self.subnet = subnet
    }

    // The selected computer determines where authentication goes. A pasted
    // Direct Network link supplies only its token, never a new destination.
    public func pairingPasscode(from input: String) throws(ViewerError) -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = ViewerError("Enter a passcode or paste the complete Direct Network link from TailRemote.")
        guard !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        if !text.contains("/") && !text.contains(":") && !text.contains("\\") { return text }

        guard let link = URLComponents(string: text, encodingInvalidCharacters: false),
              link.scheme?.lowercased() == "http", link.user == nil, link.password == nil,
              link.query == nil, link.fragment == nil, link.host != nil, link.port != nil,
              link.percentEncodedPath.hasPrefix("/t/") else { throw invalid }
        guard link.percentEncodedHost == ip, link.port == port else {
            throw ViewerError("This link has a different address or port. Copy the link for the computer shown above.")
        }
        var token = link.percentEncodedPath.dropFirst(3)
        if token.last == "/" { token = token.dropLast() }
        guard !token.isEmpty, token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { throw invalid }
        return String(token)
    }

    // Both an authenticated host status and a matching local subnet are
    // required before switching a Tailscale destination to its LAN listener.
    public static func preferred(for host: Host, matching url: String? = nil, networks: [LocalSubnet] = LocalSubnet.current) -> Self? {
        guard host.sameDevice != true, let direct = host.direct, direct.enabled, direct.listening else { return nil }
        for entry in host.lan ?? [] where direct.addresses.contains(where: { $0.address == entry.ip }) {
            if let address = LANAddress(entry.ip, port: direct.port, networks: networks),
               url == nil || url == address.url.absoluteString { return address }
        }
        return nil
    }
}
