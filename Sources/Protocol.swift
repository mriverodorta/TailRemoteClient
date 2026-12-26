import CoreGraphics
import Foundation

struct ViewerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Endpoint: Equatable {
    let url: URL

    init(_ input: String) throws {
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

enum DisplayKind: String {
    case physical = "Physical"
    case virtual = "Virtual"
}

struct Host: Decodable {
    struct LAN: Decodable { let ip: String; var mac: String? }
    struct Direct: Decodable {
        struct Address: Decodable { let address: String }
        let enabled, listening: Bool
        let port: Int
        let addresses: [Address]
    }
    // Capabilities are optional, including on hosts with a newer version string.
    struct Update: Decodable {
        let current: String?
        var available, state, notes: String?
        var progress: Double?
        init(from decoder: Decoder) throws {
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
    struct WakePeer: Decodable, Identifiable {
        let id, name, mac, broadcast: String
    }
    // Unsupported optional metadata must not invalidate a usable host.
    struct WakeList: Decodable {
        let peers: [WakePeer]
        init(from decoder: Decoder) throws {
            peers = (try? [WakePeer](from: decoder)) ?? []
        }
    }
    var wakeablePeers: WakeList?
    var update: Update?
    var codecs: [String]?
    var lan: [LAN]?
    var direct: Direct?
    var url: String?
    struct Display: Decodable {
        let id: String
        let primary, isVirtual, canRestore: Bool?
        var name: String?
        var hdr: Bool?
        var refreshRate: Double?
        var modes: [[Int]]?
        var physicalModes: [ScreenMode] {
            guard kind == .physical else { return [] }
            var result = [ScreenMode]()
            for row in (modes ?? []).prefix(200) where row.count == 3 && (1...2).contains(row[2]) {
                if let mode = try? ScreenMode(size: CGSize(width: row[0], height: row[1]), scale: CGFloat(row[2])),
                   !result.contains(mode) { result.append(mode) }
            }
            return result
        }
        var removableVirtual: Bool {
            id == "virtual" && isVirtual == true && primary != true && canRestore != true
        }
        var kind: DisplayKind { isVirtual == true || id == "virtual" ? .virtual : .physical }
        let width, height, pixelWidth, pixelHeight: Int?
    }
    struct Connection: Decodable {
        let id: String
        var width, height: Int?
        var fps: Double?
        var framesEncoded: Int?
    }
    let platform: String?
    var sessions: [Connection]?
    var invalidOwnership = false
    var virtualDisplays: Bool?
    var sessionLocked: Bool?
    let sameDevice, screenRecording, accessibility: Bool?
    let displays: [Display]

    // Some Mac hosts omit a feature flag. Require positive permission and ownership evidence.
    var canOfferDesktop: Bool {
        platform == "macos" && displays.isEmpty && virtualDisplays != false && !invalidOwnership &&
            sameDevice == false && screenRecording == true && accessibility == true &&
            sessions?.isEmpty == true && sessionLocked != true
    }

    var streamingVirtualDisplay: Bool {
        guard sameDevice == true, let sessions, sessions.count == 1,
              let width = sessions[0].width, let height = sessions[0].height,
              width > 0, height > 0 else { return false }
        let matching = displays.filter { $0.pixelWidth == width && $0.pixelHeight == height }
        return matching.count == 1 && matching[0].isVirtual == true
    }

    func selectedDisplay(preferred: String? = nil) throws -> String {
        if sameDevice == true { throw ViewerError("This is your own Mac. Enter the TailRemote address of a different computer.") }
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
    init(from decoder: Decoder) throws {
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
    init(from decoder: Decoder) throws {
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
    init(from decoder: Decoder) throws {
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

struct ScreenMode: Codable, Equatable {
    let width, height: Int
    let hiDPI: Bool

    init(size: CGSize, scale: CGFloat) throws {
        let limit: CGFloat = scale == 2 ? 4096 : 8192
        guard scale == 1 || scale == 2,
              (640...limit).contains(size.width), (600...limit).contains(size.height) else {
            throw ViewerError("TailRemote cannot match this screen size.")
        }
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())
        hiDPI = scale == 2
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let w = try fields.decode(Int.self, forKey: .width)
        let h = try fields.decode(Int.self, forKey: .height)
        try self.init(size: CGSize(width: w, height: h), scale: fields.decode(Bool.self, forKey: .hiDPI) ? 2 : 1)
    }

    init?(_ display: Host.Display) {
        guard let width = display.width, let height = display.height else { return nil }
        let scale: CGFloat = display.pixelWidth == width ? 1 : 2
        try? self.init(size: CGSize(width: width, height: height), scale: scale)
        guard matches(display) else { return nil }
    }

    var label: String { "\(width) × \(height)" + (hiDPI ? " Retina" : "") }

    func matches(_ display: Host.Display) -> Bool {
        let scale = hiDPI ? 2 : 1
        return display.width == width && display.height == height &&
            display.pixelWidth == width * scale && display.pixelHeight == height * scale
    }
}

struct Offer: Encodable {
    let sdp, displayID, clientId: String
    var fps = 60
    var maxBitrateMbps: Int?
    let audio = false
    let showCursor = false
    var codec = "H264"
    var preferredCodec: String?
    var hdr: Bool?
    var switchDirection: Bool?
    var hevcLevel: Int?
    var maxWidth: Int?
    var maxHeight: Int?
}
struct Answer: Decodable { let sessionID, sdp: String }

struct Point: Equatable {
    let x, y: UInt16
}

enum Geometry {
    static func actual(_ pixels: CGSize, in area: CGRect, scale: CGFloat, offset: inout CGPoint) -> CGRect {
        guard scale > 0 else { return .zero }
        let w = pixels.width / scale, h = pixels.height / scale
        let dx = max(0, (w - area.width) / 2), dy = max(0, (h - area.height) / 2)
        offset.x = min(dx, max(-dx, offset.x))
        offset.y = min(dy, max(-dy, offset.y))
        func align(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        return CGRect(x: align(area.midX - w / 2 + offset.x), y: align(area.midY - h / 2 + offset.y), width: w, height: h)
    }

    static func fit(_ size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = scale * size.width, h = scale * size.height
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    // The AppKit input surface uses a top-left origin, like the host.
    static func point(_ p: CGPoint, _ rect: CGRect, clamp: Bool = false) -> Point? {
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

enum Wire {
    static func text(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.count <= Int(UInt16.max) else { return nil }
        var data = Data([7])
        data.little(UInt16(text.utf8.count))
        data.append(contentsOf: text.utf8)
        return data
    }

    static func key(_ code: String, down: Bool, mods: UInt8, repeated: Bool = false) -> Data {
        let bytes = code.utf8.prefix(255)
        return Data([down ? 5 : 6, mods, repeated ? 1 : 0, UInt8(bytes.count)]) + Data(bytes)
    }

    static func pointer(_ p: Point, button: UInt8? = nil, down: Bool = false, mods: UInt8, sequence: UInt32) -> Data {
        var data = Data([button == nil ? 1 : (down ? 2 : 3), mods])
        if let button { data.append(button) }
        data.little(p.x)
        data.little(p.y)
        data.little(sequence)
        return data
    }

    static func magnify(_ point: Point, phase: UInt8, amount: Float) -> Data {
        var data = Data([8, phase, 1])
        data.little(point.x)
        data.little(point.y)
        data.little(amount.bitPattern)
        return data
    }

    static func wheel(_ p: Point, dx: Float, dy: Float, mods: UInt8, pixel: Bool) -> Data {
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
struct CaptureLimit: Encodable {
    let updateMaxSize = true
    let maxWidth, maxHeight: Int
    init(_ limit: Int?) { maxWidth = limit ?? 0; maxHeight = limit ?? 0 }

    static func acknowledged(_ data: Data) -> Bool {
        struct Reply: Decodable { let maxSizeApplied: Bool }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.maxSizeApplied == true
    }
}
