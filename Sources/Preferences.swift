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
    static func read(_ destination: String? = nil, store: UserDefaults = .standard) -> Self {
        for key in [destination.map(Self.key), Self.defaultsKey].compactMap({ $0 }) {
            if let data = store.data(forKey: key), let options = try? JSONDecoder().decode(Self.self, from: data) {
                return options
            }
        }
        return Self()
    }
    func save(_ destination: String? = nil, store: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            store.set(data, forKey: destination.map(Self.key) ?? Self.defaultsKey)
        }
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
