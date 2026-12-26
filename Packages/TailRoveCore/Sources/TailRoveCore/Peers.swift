import Foundation

public struct StreamTarget: Equatable, Encodable, Sendable {
    public init(fps: Int, maxBitrateMbps: Int) { self.fps = fps; self.maxBitrateMbps = maxBitrateMbps }
    public var fps: Int
    public var maxBitrateMbps: Int
    public let updateBitrate = true
    public static let legacy = Self(fps: 60, maxBitrateMbps: 25)
    public static let rates = [30, 60, 90, 120]
    public var label: String { "\(fps) FPS · \(maxBitrateMbps) Mbps cap" }
}

public struct EncoderStats: Decodable, Sendable {
    public init(networkPath: String?) { self.networkPath = networkPath }
    public var avgEncodeMs: Double?
    public var framesPerSecond: Double?
    public var hdr: Bool?
    public var networkPath, encoderImplementation: String?
    public var route: String? {
        if networkPath == "direct" { return "Direct" }
        if networkPath == "peer-relay" { return "Peer relay" }
        if networkPath?.hasPrefix("relay:") == true { return "DERP relay" }
        return nil
    }
}

public struct TailPeer: Decodable, Equatable, Sendable {
    public let url: String
    public let name: String
    public let os: String?
    public let available: Bool
    public var id, deviceType, networkPath, lastSeen: String?
    public var viewing, canWake: Bool?
    public var latencyMs: Int?

    public var wakeID: String? {
        guard !available, canWake == true, let id,
              id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{1,127}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

}

extension TailPeer {
    private enum Key: String, CodingKey { case url, name, os, available, id, deviceType, networkPath, lastSeen, viewing, canWake, latencyMs }
    public init(from decoder: Decoder) throws {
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
