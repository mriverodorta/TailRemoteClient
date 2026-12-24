import SwiftUI
import CryptoKit

enum PlaybackMode: String, CaseIterable, Codable {
    case interactive = "Interactive", balanced = "Balanced", smooth = "Smooth"
    var detail: String {
        switch self {
        case .interactive: return "Show each frame immediately for fast input."
        case .balanced: return "Allow a short delay when network timing varies."
        case .smooth: return "Buffer more frames for video playback. Input can feel slower."
        }
    }
}

enum VideoCodec: String, CaseIterable, Codable {
    case auto = "Automatic", h264 = "H.264", hevc = "HEVC"
}

enum ConnectionPolicy: String, CaseIterable, Codable {
    case automatic = "Trusted LAN first"
    case encrypted = "HTTPS setup · Direct media allowed"
    case tail = "Tailscale only"
}

// Store viewer choices separately from authentication material. Aliases of
// the same verified endpoint deliberately share settings.
struct ViewerOptions: Codable, Equatable {
    var policy = ConnectionPolicy.automatic
    var codec = VideoCodec.auto
    var mode = PlaybackMode.balanced
    var clipboardToRemote = true
    var clipboardFromRemote = true
    var matchDisplay = true
    var reconnect = true
    var resumeCapture = true

    static let defaultsKey = "viewer.defaults.v1"
    static func key(_ destination: String) -> String {
        "viewer.options.v1." + Data(SHA256.hash(data: Data(destination.utf8))).base64EncodedString()
    }
    // Full v1 snapshots also decode as overrides. Keep their explicit values
    // until the user chooses Use Defaults. New records contain only edited fields.
    private struct Overrides: Codable {
        var policy: ConnectionPolicy?
        var codec: VideoCodec?
        var mode: PlaybackMode?
        var clipboardToRemote: Bool?
        var clipboardFromRemote: Bool?
        var matchDisplay: Bool?
        var reconnect: Bool?
        var resumeCapture: Bool?

        var labels: [String] {
            var result = [String]()
            if policy != nil { result.append("Connection") }
            if codec != nil { result.append("Codec") }
            if mode != nil { result.append("Playback") }
            if clipboardToRemote != nil { result.append("Paste on remote Mac") }
            if clipboardFromRemote != nil { result.append("Copy to this Mac") }
            if matchDisplay != nil { result.append("Match display") }
            if reconnect != nil { result.append("Reconnect") }
            if resumeCapture != nil { result.append("Resume capture") }
            return result
        }
    }

    private static func overrides(_ id: String, _ store: UserDefaults) -> Overrides {
        guard let data = store.data(forKey: key(id)) else { return Overrides() }
        return (try? JSONDecoder().decode(Overrides.self, from: data)) ?? Overrides()
    }

    static func customizations(_ id: String, store: UserDefaults = .standard) -> [String] {
        overrides(id, store).labels
    }

    static func read(_ destination: String? = nil, store: UserDefaults = .standard) -> Self {
        var value = store.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        guard let destination else { return value }
        let local = overrides(destination, store)
        if let field = local.policy { value.policy = field }
        if let field = local.codec { value.codec = field }
        if let field = local.mode { value.mode = field }
        if let field = local.clipboardToRemote { value.clipboardToRemote = field }
        if let field = local.clipboardFromRemote { value.clipboardFromRemote = field }
        if let field = local.matchDisplay { value.matchDisplay = field }
        if let field = local.reconnect { value.reconnect = field }
        if let field = local.resumeCapture { value.resumeCapture = field }
        return value
    }

    func save(_ destination: String? = nil, since original: Self? = nil, store: UserDefaults = .standard) {
        guard let destination else {
            if let data = try? JSONEncoder().encode(self) { store.set(data, forKey: Self.defaultsKey) }
            return
        }
        let defaults = Self.read(store: store)
        let old = original ?? Self.read(destination, store: store)
        var patch = Self.overrides(destination, store)
        if old.policy != policy { patch.policy = policy == defaults.policy ? nil : policy }
        if old.codec != codec { patch.codec = codec == defaults.codec ? nil : codec }
        if old.mode != mode { patch.mode = mode == defaults.mode ? nil : mode }
        if old.clipboardToRemote != clipboardToRemote { patch.clipboardToRemote = clipboardToRemote == defaults.clipboardToRemote ? nil : clipboardToRemote }
        if old.clipboardFromRemote != clipboardFromRemote { patch.clipboardFromRemote = clipboardFromRemote == defaults.clipboardFromRemote ? nil : clipboardFromRemote }
        if old.matchDisplay != matchDisplay { patch.matchDisplay = matchDisplay == defaults.matchDisplay ? nil : matchDisplay }
        if old.reconnect != reconnect { patch.reconnect = reconnect == defaults.reconnect ? nil : reconnect }
        if old.resumeCapture != resumeCapture { patch.resumeCapture = resumeCapture == defaults.resumeCapture ? nil : resumeCapture }
        if patch.labels.isEmpty {
            store.removeObject(forKey: Self.key(destination))
        } else if let data = try? JSONEncoder().encode(patch) {
            store.set(data, forKey: Self.key(destination))
        }
    }

    static func savePlayback(_ mode: PlaybackMode, for id: String, store: UserDefaults = .standard) {
        var value = read(id, store: store)
        let old = value
        value.mode = mode
        value.save(id, since: old, store: store)
    }
}

enum ShortcutChoice: String, CaseIterable {
    case grabG = "⌃⌥⇧G", grabK = "⌃⌥⇧K", grabR = "⌃⌥⇧R"
    case fullF = "⌃⌘F", fullReturn = "⌃⌘↩", fullD = "⌃⌘D"
    static let captureChoices: [Self] = [.grabG, .grabK, .grabR]
    static let fullChoices: [Self] = [.fullF, .fullReturn, .fullD]
    var code: UInt16 {
        switch self {
        case .grabG: 5
        case .grabK: 40
        case .grabR: 15
        case .fullF: 3
        case .fullReturn: 36
        case .fullD: 2
        }
    }
    static var capture: Self {
        let key = UserDefaults.standard.string(forKey: "captureShortcut")
        return captureChoices.first { $0.rawValue == key } ?? .grabG
    }
    static var full: Self {
        let key = UserDefaults.standard.string(forKey: "fullShortcut")
        return fullChoices.first { $0.rawValue == key } ?? .fullF
    }
}
