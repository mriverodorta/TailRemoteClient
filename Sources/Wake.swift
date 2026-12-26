import TailRoveCore
import Foundation
import Darwin

struct WakeTarget: Codable, Equatable {
    let hardware: [UInt8]
    let networkID: String
    let address: String
    let port: Int

    static func make(hardware text: String, pair: LANPair) -> Self? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { $0.count <= 2 ? UInt8($0, radix: 16) : nil }
        guard parts.count == 6, bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }),
              let networkID = pair.networkID else { return nil }
        return Self(hardware: bytes, networkID: networkID, address: pair.address.ip, port: pair.address.port)
    }

    var packet: Data {
        var data = Data(repeating: 255, count: 6)
        for _ in 0..<16 { data.append(contentsOf: hardware) }
        return data
    }

    static func key(_ destination: String) -> String { ViewerOptions.key(destination) + ".wake" }

    func send() async throws {
        guard hardware.count == 6, let lan = LANAddress(address, port: port),
              let pair = await LANPair.resolve(lan, tail: nil), pair.networkID == networkID,
              lan.subnet.mask.nonzeroBitCount >= 8 else {
            throw ViewerError("Reconnect to the original local network to wake this computer.")
        }
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw ViewerError("Cannot open the network interface.") }
        defer { Darwin.close(socket) }
        var index = if_nametoindex(lan.subnet.interface)
        var yes: Int32 = 1
        guard index != 0, setsockopt(socket, IPPROTO_IP, IP_BOUND_IF, &index, 4) == 0,
              setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &yes, 4) == 0 else {
            throw ViewerError("Wake-on-LAN is unavailable on this interface.")
        }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_addr.s_addr = (lan.subnet.address | ~lan.subnet.mask).bigEndian
        target.sin_port = UInt16(9).bigEndian
        let payload = packet
        let sent = withUnsafePointer(to: &target) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                payload.withUnsafeBytes { sendto(socket, $0.baseAddress, $0.count, 0, dest, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard sent == payload.count else { throw ViewerError("Could not send the wake request.") }
    }
}
