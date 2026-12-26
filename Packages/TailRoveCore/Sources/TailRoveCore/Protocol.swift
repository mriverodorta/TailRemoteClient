import CoreGraphics
import Foundation

public struct ViewerError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Endpoint: Equatable, Sendable {
    public let url: URL

    public init(_ input: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = text.contains("://") ? text : "https://" + text
        guard var parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https", let name = parts.host?.lowercased(),
              name.range(of: #"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+ts\.net$"#, options: .regularExpression) != nil,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", (1...65535).contains(parts.port ?? 7443)
        else { throw ViewerError("Enter a Tailscale HTTPS link or a computer name ending in .ts.net.") }
        parts.scheme = "https"
        parts.host = name
        parts.port = parts.port ?? 7443
        parts.path = ""
        guard let url = parts.url else { throw ViewerError("Check the computer address.") }
        self.url = url
    }
}

public enum DisplayKind: String, Sendable {
    case physical = "Physical"
    case virtual = "Virtual"
}

public struct Host: Decodable, Sendable {
    public struct LAN: Decodable, Sendable {
        public let ip: String
        public var mac: String?
        public init(ip: String, mac: String? = nil) { self.ip = ip; self.mac = mac }
    }
    public struct Direct: Decodable, Sendable {
        public struct Address: Decodable, Sendable {
            public let address: String
            public init(address: String) { self.address = address }
        }
        public init(enabled: Bool, listening: Bool, port: Int, addresses: [Address]) {
            self.enabled = enabled
            self.listening = listening
            self.port = port
            self.addresses = addresses
        }
        public let enabled, listening: Bool
        public let port: Int
        public let addresses: [Address]
    }
    // Capabilities are optional, including on hosts with a newer version string.
    public struct Update: Decodable, Sendable {
        public let current: String?
        public var available, state, notes: String?
        public var progress: Double?
        public init(from decoder: Decoder) throws {
            // A differently shaped update feed must never block a connection.
            struct Info: Decodable { let current: String }
            struct Details: Decodable {
                var available, state, notes: String?
                var progress: Double?
            }
            if let detail = try? Details(from: decoder) {
                available = detail.available.map { String($0.prefix(64)) }
                state = detail.state
                notes = detail.notes.map { String($0.prefix(1600)) }
                progress = detail.progress.map { min(1, max(0, $0)) }
            }
            current = try? Info(from: decoder).current
        }
    }
    public struct WakePeer: Decodable, Identifiable, Sendable {
        public let id, name, mac, broadcast: String
    }
    // Unsupported optional metadata must not invalidate a usable host.
    public struct WakeList: Decodable, Sendable {
        public let peers: [WakePeer]
        public init(from decoder: Decoder) throws {
            peers = (try? [WakePeer](from: decoder)) ?? []
        }
    }
    public var wakeablePeers: WakeList?
    public var update: Update?
    public var codecs: [String]?
    public var lan: [LAN]?
    public var direct: Direct?
    public var url: String?
    public struct Display: Decodable, Sendable {
        public let id: String
        public let primary, isVirtual, canRestore: Bool?
        public var name: String?
        public var hdr: Bool?
        public var refreshRate: Double?
        public var modes: [[Int]]?
        public var physicalModes: [ScreenMode] {
            guard kind == .physical else { return [] }
            var result = [ScreenMode]()
            for row in (modes ?? []).prefix(200) where row.count == 3 && (1...2).contains(row[2]) {
                if let mode = try? ScreenMode(size: CGSize(width: row[0], height: row[1]), scale: CGFloat(row[2])),
                   !result.contains(mode) { result.append(mode) }
            }
            return result
        }
        public var removableVirtual: Bool {
            id == "virtual" && isVirtual == true && primary != true && canRestore != true
        }
        public var kind: DisplayKind { isVirtual == true || id == "virtual" ? .virtual : .physical }
        public let width, height, pixelWidth, pixelHeight: Int?
    }
    public struct Connection: Decodable, Sendable {
        public let id: String
        public var width, height: Int?
        public var fps: Double?
        public var framesEncoded: Int?
    }
    public let platform: String?
    public var sessions: [Connection]?
    public var invalidOwnership = false
    public var virtualDisplays: Bool?
    public var sessionLocked: Bool?
    public let sameDevice, screenRecording, accessibility: Bool?
    public let displays: [Display]

    // Some Mac hosts omit a feature flag. Require positive permission and ownership evidence.
    public var canOfferDesktop: Bool {
        platform == "macos" && displays.isEmpty && virtualDisplays != false && !invalidOwnership &&
            sameDevice == false && screenRecording == true && accessibility == true &&
            sessions?.isEmpty == true && sessionLocked != true
    }

    public var streamingVirtualDisplay: Bool {
        guard sameDevice == true, let sessions, sessions.count == 1,
              let width = sessions[0].width, let height = sessions[0].height,
              width > 0, height > 0 else { return false }
        let matching = displays.filter { $0.pixelWidth == width && $0.pixelHeight == height }
        return matching.count == 1 && matching[0].isVirtual == true
    }

    public func selectedDisplay(preferred: String? = nil) throws -> String {
        if sameDevice == true { throw ViewerError("This is your own device. Enter the TailRemote address of a different computer.") }
        if screenRecording == false { throw ViewerError("Allow Screen Recording on the remote Mac.") }
        if accessibility == false { throw ViewerError("Allow Accessibility on the remote Mac to control it.") }
        if let preferred, displays.contains(where: { $0.id == preferred && $0.kind == .physical }) {
            return preferred
        }
        guard let display = displays.first(where: { $0.primary == true }) ?? displays.first else {
            throw ViewerError("The remote computer has no available display.")
        }
        return display.id
    }
}

extension Host {
    private enum Key: String, CodingKey {
        case platform, sessions, sameDevice, screenRecording, accessibility, displays, wakeablePeers, update,
             codecs, lan, direct, url, virtualDisplays, sessionLocked, connections
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        // Authorization and identity must remain strict. An unknown owner never grants control.
        sameDevice = try c.decodeIfPresent(Bool.self, forKey: .sameDevice)
        accessibility = try c.decodeIfPresent(Bool.self, forKey: .accessibility)
        screenRecording = try c.decodeIfPresent(Bool.self, forKey: .screenRecording)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        displays = try c.decode([Display].self, forKey: .displays)
        guard Set(displays.map(\.id)).count == displays.count, displays.allSatisfy({ !$0.id.isEmpty })
        else { throw ViewerError("Ambiguous display list. Refresh the host.") }
        codecs = try? c.decode([String].self, forKey: .codecs)
        lan = try? c.decode([LAN].self, forKey: .lan)
        direct = try? c.decode(Direct.self, forKey: .direct)
        update = try? c.decode(Update.self, forKey: .update)
        wakeablePeers = try? c.decode(WakeList.self, forKey: .wakeablePeers)
        virtualDisplays = try c.decodeIfPresent(Bool.self, forKey: .virtualDisplays)
        sessionLocked = try c.decodeIfPresent(Bool.self, forKey: .sessionLocked)
        sessions = try? c.decode([Connection].self, forKey: .sessions)
        let ids = sessions?.map(\.id) ?? []
        let total = try? c.decode(Int.self, forKey: .connections)
        invalidOwnership = (c.contains(.sessions) && sessions == nil) ||
            (c.contains(.connections) && total != ids.count) || ids.contains("") || Set(ids).count != ids.count
        if invalidOwnership { sessions = nil }
    }
}

extension Host.Connection {
    private enum Key: String, CodingKey { case id, width, height, fps, framesEncoded }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        id = try c.decode(String.self, forKey: .id)
        width = try? c.decode(Int.self, forKey: .width)
        height = try? c.decode(Int.self, forKey: .height)
        fps = try? c.decode(Double.self, forKey: .fps)
        framesEncoded = try? c.decode(Int.self, forKey: .framesEncoded)
    }
}

extension Host.Display {
    private enum Key: CodingKey {
        case id, name, primary, isVirtual, canRestore, hdr, width, height, pixelWidth, pixelHeight, refreshRate, modes
    }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        id = try fields.decode(String.self, forKey: .id)
        primary = try fields.decodeIfPresent(Bool.self, forKey: .primary)
        isVirtual = try fields.decodeIfPresent(Bool.self, forKey: .isVirtual)
        canRestore = try fields.decodeIfPresent(Bool.self, forKey: .canRestore)
        name = try? fields.decode(String.self, forKey: .name)
        hdr = try? fields.decode(Bool.self, forKey: .hdr)
        refreshRate = try? fields.decode(Double.self, forKey: .refreshRate)
        modes = try? fields.decode([[Int]].self, forKey: .modes)
        width = try fields.decodeIfPresent(Int.self, forKey: .width)
        height = try fields.decodeIfPresent(Int.self, forKey: .height)
        pixelWidth = try fields.decodeIfPresent(Int.self, forKey: .pixelWidth)
        pixelHeight = try fields.decodeIfPresent(Int.self, forKey: .pixelHeight)
    }
}

public struct ScreenMode: Codable, Equatable, Sendable {
    public let width, height: Int
    public let hiDPI: Bool

    public init(size: CGSize, scale: CGFloat) throws {
        let limit: CGFloat = scale == 2 ? 4096 : 8192
        guard scale == 1 || scale == 2,
              (640...limit).contains(size.width), (600...limit).contains(size.height) else {
            throw ViewerError("TailRemote cannot match this screen size.")
        }
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())
        hiDPI = scale == 2
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let w = try fields.decode(Int.self, forKey: .width)
        let h = try fields.decode(Int.self, forKey: .height)
        try self.init(size: CGSize(width: w, height: h), scale: fields.decode(Bool.self, forKey: .hiDPI) ? 2 : 1)
    }

    public init?(_ display: Host.Display) {
        guard let width = display.width, let height = display.height else { return nil }
        let scale: CGFloat = display.pixelWidth == width ? 1 : 2
        try? self.init(size: CGSize(width: width, height: height), scale: scale)
        guard matches(display) else { return nil }
    }

    public var label: String { "\(width) × \(height)" + (hiDPI ? " Retina" : "") }

    public func matches(_ display: Host.Display) -> Bool {
        let scale = hiDPI ? 2 : 1
        return display.width == width && display.height == height &&
            display.pixelWidth == width * scale && display.pixelHeight == height * scale
    }
}

public struct Offer: Encodable, Sendable {
    public init(sdp: String, displayID: String, clientId: String, fps: Int = 60, maxBitrateMbps: Int? = nil,
         codec: String = "H264", preferredCodec: String? = nil, hdr: Bool? = nil, switchDirection: Bool? = nil,
         hevcLevel: Int? = nil, maxWidth: Int? = nil, maxHeight: Int? = nil) {
        self.sdp = sdp
        self.displayID = displayID
        self.clientId = clientId
        self.fps = fps
        self.maxBitrateMbps = maxBitrateMbps
        self.codec = codec
        self.preferredCodec = preferredCodec
        self.hdr = hdr
        self.switchDirection = switchDirection
        self.hevcLevel = hevcLevel
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
    }
    public let sdp, displayID, clientId: String
    public var fps = 60
    public var maxBitrateMbps: Int?
    public let audio = false
    public let showCursor = false
    public var codec = "H264"
    public var preferredCodec: String?
    public var hdr: Bool?
    public var switchDirection: Bool?
    public var hevcLevel: Int?
    public var maxWidth: Int?
    public var maxHeight: Int?
}
public struct Answer: Decodable, Sendable { public let sessionID, sdp: String }

public struct Point: Equatable, Sendable {
    public let x, y: UInt16
    public init(x: UInt16, y: UInt16) { self.x = x; self.y = y }
}

public enum Geometry: Sendable {
    public static func actual(_ pixels: CGSize, in area: CGRect, scale: CGFloat, offset: inout CGPoint) -> CGRect {
        guard scale > 0 else { return .zero }
        let w = pixels.width / scale, h = pixels.height / scale
        let dx = max(0, (w - area.width) / 2), dy = max(0, (h - area.height) / 2)
        offset.x = min(dx, max(-dx, offset.x))
        offset.y = min(dy, max(-dy, offset.y))
        func align(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        return CGRect(x: align(area.midX - w / 2 + offset.x), y: align(area.midY - h / 2 + offset.y), width: w, height: h)
    }

    public static func fit(_ size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = scale * size.width, h = scale * size.height
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    // The viewer input surface uses a top-left origin, like the host.
    public static func point(_ p: CGPoint, _ rect: CGRect, clamp: Bool = false) -> Point? {
        guard rect.width > 0, rect.height > 0, clamp || rect.contains(p) else { return nil }
        func unit(_ value: CGFloat) -> UInt16 { UInt16((min(1, max(0, value)) * 65535).rounded()) }
        return Point(x: unit((p.x - rect.minX) / rect.width), y: unit((p.y - rect.minY) / rect.height))
    }
}

private extension Data {
    mutating func little<T: FixedWidthInteger>(_ n: T) {
        Swift.withUnsafeBytes(of: n.littleEndian) { append(contentsOf: $0) }
    }
}

public enum Wire: Sendable {
    public static func text(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.count <= Int(UInt16.max) else { return nil }
        var data = Data([7])
        data.little(UInt16(text.utf8.count))
        data.append(contentsOf: text.utf8)
        return data
    }

    public static func key(_ code: String, down: Bool, mods: UInt8, repeated: Bool = false) -> Data {
        let bytes = code.utf8.prefix(255)
        return Data([down ? 5 : 6, mods, repeated ? 1 : 0, UInt8(bytes.count)]) + Data(bytes)
    }

    public static func pointer(_ p: Point, button: UInt8? = nil, down: Bool = false, mods: UInt8, sequence: UInt32) -> Data {
        var data = Data([button == nil ? 1 : (down ? 2 : 3), mods])
        if let button { data.append(button) }
        data.little(p.x)
        data.little(p.y)
        data.little(sequence)
        return data
    }

    public static func magnify(_ point: Point, phase: UInt8, amount: Float) -> Data {
        var data = Data([8, phase, 1])
        data.little(point.x)
        data.little(point.y)
        data.little(amount.bitPattern)
        return data
    }

    public static func wheel(_ p: Point, dx: Float, dy: Float, mods: UInt8, pixel: Bool) -> Data {
        var data = Data([4, mods, pixel ? 3 : 2])
        data.little(p.x)
        data.little(p.y)
        data.little(dx.bitPattern)
        data.little(dy.bitPattern)
        return data
    }
}

// Older /stream handlers can return HTTP 200 while ignoring size fields.
// Only an explicit acknowledgement lets us keep this WebRTC session.
public struct CaptureLimit: Encodable, Sendable {
    public let updateMaxSize = true
    public let maxWidth, maxHeight: Int
    public init(_ limit: Int?) { maxWidth = limit ?? 0; maxHeight = limit ?? 0 }

    public static func acknowledged(_ data: Data) -> Bool {
        struct Reply: Decodable { let maxSizeApplied: Bool }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.maxSizeApplied == true
    }
}

/// Avoid ambiguity with Foundation.Host.
public typealias RemoteHost = Host
