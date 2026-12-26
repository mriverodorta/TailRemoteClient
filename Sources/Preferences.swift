import SwiftUI
import CryptoKit

enum PlaybackMode: String, CaseIterable, Codable {
    case interactive = "Interactive", balanced = "Balanced", smooth = "Smooth"
    var detail: String {
        switch self {
        case .interactive: return "Show each frame immediately for fast input."
        case .balanced: return "Buffer up to 50 ms during uneven frame delivery."
        case .smooth: return "Buffer up to 115 ms for video playback. Input can feel slower."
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
    var videoProfile = VideoProfile.automatic
    var customFPS = 60
    var bitrateCap = 25
    var virtualHz = 0
    var backgroundVideo = true
    var fileTransfers = false
    var secureTransfers = false
    var richPaste = false
    var extraButtons = true
    var allowHDR = true
    var mode = PlaybackMode.balanced
    var clipboardToRemote = true
    var clipboardFromRemote = true
    var matchDisplay = true
    var screens = DisplaySettings()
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
        var videoProfile: VideoProfile?
        var customFPS: Int?
        var bitrateCap: Int?
        var virtualHz: Int?
        var backgroundVideo: Bool?
        var fileTransfers: Bool?
        var secureTransfers: Bool?
        var richPaste: Bool?
        var extraButtons: Bool?
        var allowHDR: Bool?
        var mode: PlaybackMode?
        var clipboardToRemote: Bool?
        var clipboardFromRemote: Bool?
        var matchDisplay: Bool?
        var screens: DisplaySettings?
        var reconnect: Bool?
        var resumeCapture: Bool?

        var labels: [String] {
            var result = [String]()
            if policy != nil { result.append("Connection") }
            if codec != nil { result.append("Codec") }
            if videoProfile != nil { result.append("Video profile") }
            if customFPS != nil { result.append("Frame rate") }
            if bitrateCap != nil { result.append("Bitrate cap") }
            if virtualHz != nil { result.append("Virtual refresh rate") }
            if backgroundVideo != nil { result.append("Background video") }
            if fileTransfers != nil { result.append("File transfers") }
            if secureTransfers != nil { result.append("Require HTTPS transfers") }
            if richPaste != nil { result.append("Formatted paste") }
            if extraButtons != nil { result.append("Mouse side buttons") }
            if allowHDR != nil { result.append("HDR") }
            if mode != nil { result.append("Playback") }
            if clipboardToRemote != nil { result.append("Paste on remote Mac") }
            if clipboardFromRemote != nil { result.append("Copy to this Mac") }
            if let screens, screens != DisplaySettings() { result.append("Display arrangement and startup screen") }
            if matchDisplay != nil { result.append("Match display") }
            if reconnect != nil { result.append("Reconnect") }
            if resumeCapture != nil { result.append("Resume capture") }
            return result
        }
    }

    // Decode each field independently. Preserve unrecognized keys and future enum
    // values on disk when editing other fields, including live playback updates.
    private struct Record {
        var raw = [String: Any]()
        var fields = Overrides()
        var unsafe = false
        // Isolate malformed or future screen fields. A damaged consent flag
        // is off until the user explicitly turns it on again.
        static func screenFields(_ raw: [String: Any]) -> DisplaySettings {
            var valid = [String: Any]()
            for (name, value) in raw {
                var fragment: [String: Any] = ["positions": [String: Any]()]
                fragment[name] = value
                if let data = try? JSONSerialization.data(withJSONObject: fragment),
                   (try? JSONDecoder().decode(DisplaySettings.self, from: data)) != nil,
                   !(value is NSNull) {
                    valid[name] = value
                } else if name == "displayIDs" {
                    valid[name] = [String]()
                } else if ["restoreWindows", "keepVirtual", "rememberLayout"].contains(name) {
                    valid[name] = false
                }
            }
            if valid["positions"] == nil { valid["positions"] = [String: Any]() }
            guard let data = try? JSONSerialization.data(withJSONObject: valid),
                  let settings = try? JSONDecoder().decode(DisplaySettings.self, from: data) else {
                return DisplaySettings(keepVirtual: false, rememberLayout: false, restoreWindows: false)
            }
            return settings
        }

        init(_ key: String, _ store: UserDefaults) {
            guard let object = store.object(forKey: key) else { return }
            guard let data = object as? Data,
                  let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                unsafe = true
                return
            }
            raw = dictionary
            func field<T: Decodable>(_ name: String) -> T? {
                guard let value = dictionary[name],
                      let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
                else { return nil }
                return try? JSONDecoder().decode(T.self, from: data)
            }
            fields.policy = field("policy")
            fields.codec = field("codec")
            fields.videoProfile = field("videoProfile")
            fields.customFPS = field("customFPS")
            fields.bitrateCap = field("bitrateCap")
            fields.virtualHz = field("virtualHz")
            fields.backgroundVideo = field("backgroundVideo")
            fields.fileTransfers = field("fileTransfers")
            fields.secureTransfers = field("secureTransfers")
            fields.richPaste = field("richPaste")
            fields.extraButtons = field("extraButtons")
            fields.allowHDR = field("allowHDR")
            fields.mode = field("mode")
            fields.clipboardToRemote = field("clipboardToRemote")
            fields.clipboardFromRemote = field("clipboardFromRemote")
            if let nested = dictionary["screens"] as? [String: Any] {
                fields.screens = Self.screenFields(nested)
            } else if dictionary["screens"] != nil {
                fields.screens = DisplaySettings(keepVirtual: false, rememberLayout: false, restoreWindows: false)
            }
            fields.matchDisplay = field("matchDisplay")
            fields.reconnect = field("reconnect")
            fields.resumeCapture = field("resumeCapture")
            func required(_ name: String) -> Bool { key == defaultsKey || dictionary[name] != nil }
            unsafe = (required("policy") && fields.policy == nil)
                || (required("clipboardToRemote") && fields.clipboardToRemote == nil)
                || (required("clipboardFromRemote") && fields.clipboardFromRemote == nil)
                || (dictionary["secureTransfers"] != nil && fields.secureTransfers == nil)
                || (dictionary["richPaste"] != nil && fields.richPaste == nil)
                || (dictionary["fileTransfers"] != nil && fields.fileTransfers == nil)
        }
    }

    static func needsReview(_ destination: String? = nil, store: UserDefaults = .standard) -> Bool {
        Record(destination.map(key) ?? defaultsKey, store).unsafe
    }

    static func customizations(_ id: String, store: UserDefaults = .standard) -> [String] {
        Record(key(id), store).fields.labels
    }

    static func read(_ destination: String? = nil, store: UserDefaults = .standard) -> Self {
        var value = Self()
        var unsafe = false
        for name in [defaultsKey] + (destination.map { [key($0)] } ?? []) {
            let record = Record(name, store)
            unsafe = unsafe || record.unsafe
            let local = record.fields
            if let field = local.policy { value.policy = field }
            if let field = local.codec { value.codec = field }
            if let field = local.videoProfile { value.videoProfile = field }
            if let field = local.customFPS { value.customFPS = field }
            if let field = local.bitrateCap { value.bitrateCap = field }
            if let field = local.virtualHz { value.virtualHz = field }
            if let field = local.backgroundVideo { value.backgroundVideo = field }
            if let field = local.fileTransfers { value.fileTransfers = field }
            if let field = local.secureTransfers { value.secureTransfers = field }
            if let field = local.richPaste { value.richPaste = field }
            if let field = local.extraButtons { value.extraButtons = field }
            if let field = local.allowHDR { value.allowHDR = field }
            if let field = local.mode { value.mode = field }
            if let field = local.clipboardToRemote { value.clipboardToRemote = field }
            if let field = local.clipboardFromRemote { value.clipboardFromRemote = field }
            if name != defaultsKey, let field = local.screens { value.screens = field }
            if let field = local.matchDisplay { value.matchDisplay = field }
            if let field = local.reconnect { value.reconnect = field }
            if let field = local.resumeCapture { value.resumeCapture = field }
        }
        if unsafe {
            value.policy = .tail
            value.clipboardToRemote = false
            value.clipboardFromRemote = false
            value.fileTransfers = false
            value.secureTransfers = false
            value.richPaste = false
            value.resumeCapture = false
        }
        return value
    }

    // Only a deliberate review action may replace unreadable privacy fields.
    static func repair(_ destination: String? = nil, store: UserDefaults = .standard) {
        let name = destination.map(key) ?? defaultsKey
        let record = Record(name, store)
        guard record.unsafe, let object = store.object(forKey: name) else { return }
        store.set(object, forKey: name + ".recovery." + UUID().uuidString)
        var raw = record.raw
        raw["policy"] = ConnectionPolicy.tail.rawValue
        raw["clipboardToRemote"] = false
        raw["clipboardFromRemote"] = false
        raw["fileTransfers"] = false
        raw["secureTransfers"] = false
        raw["richPaste"] = false
        raw["resumeCapture"] = false
        if let data = try? JSONSerialization.data(withJSONObject: raw) { store.set(data, forKey: name) }
    }

    func save(_ destination: String? = nil, since original: Self? = nil, store: UserDefaults = .standard) {
        let name = destination.map(Self.key) ?? Self.defaultsKey
        let record = Record(name, store)
        guard !record.unsafe, !Self.needsReview(store: store) else { return }
        let defaults = Self.read(store: store)
        let old = original ?? Self.read(destination, store: store)
        var raw = record.raw
        func update<T: Equatable>(_ key: String, _ path: KeyPath<Self, T>, encode: (T) -> Any = { $0 }) {
            let value = self[keyPath: path]
            guard old[keyPath: path] != value || (destination == nil && raw[key] == nil) else { return }
            if destination != nil && defaults[keyPath: path] == value { raw.removeValue(forKey: key) }
            else { raw[key] = encode(value) }
        }
        update("policy", \.policy) { $0.rawValue }
        update("mode", \.mode) { $0.rawValue }
        update("codec", \.codec) { $0.rawValue }
        update("videoProfile", \.videoProfile) { $0.rawValue }
        update("customFPS", \.customFPS)
        update("bitrateCap", \.bitrateCap)
        update("virtualHz", \.virtualHz)
        update("backgroundVideo", \.backgroundVideo)
        update("fileTransfers", \.fileTransfers)
        update("secureTransfers", \.secureTransfers)
        update("richPaste", \.richPaste)
        update("extraButtons", \.extraButtons)
        update("allowHDR", \.allowHDR)
        update("clipboardToRemote", \.clipboardToRemote)
        update("clipboardFromRemote", \.clipboardFromRemote)
        update("resumeCapture", \.resumeCapture)
        update("reconnect", \.reconnect)
        update("matchDisplay", \.matchDisplay)
        if raw.isEmpty { store.removeObject(forKey: name) }
        else if let data = try? JSONSerialization.data(withJSONObject: raw) { store.set(data, forKey: name) }
    }

    @discardableResult
    static func saveScreens(_ value: DisplaySettings, for id: String, store: UserDefaults = .standard) -> Bool {
        let name = key(id)
        let record = Record(name, store)
        guard !record.unsafe, !needsReview(store: store), !id.isEmpty else { return false }
        var raw = record.raw
        func encoded(_ settings: DisplaySettings) -> [String: Any]? {
            guard let data = try? JSONEncoder().encode(settings) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let new = encoded(value), let old = encoded(record.fields.screens ?? DisplaySettings()) else { return false }
        var merged = raw["screens"] as? [String: Any] ?? [:]
        if raw["screens"] != nil && merged.isEmpty && !(raw["screens"] is [String: Any]) {
            store.set(store.object(forKey: name), forKey: name + ".recovery." + UUID().uuidString)
            merged = old
        }
        for key in Set(old.keys).union(new.keys) {
            if let prior = old[key] as? NSObject, prior.isEqual(new[key]) { continue }
            merged[key] = new[key]
        }
        if value.rememberLayout == false {
            for key in ["lastLayout", "lastExtended", "displayIDs", "seats", "matchedVirtual"] { merged.removeValue(forKey: key) }
        }
        if merged.count == 1, let positions = merged["positions"] as? [String: Any], positions.isEmpty { merged = [:] }
        if !merged.isEmpty && merged["positions"] == nil { merged["positions"] = [String: Any]() }
        raw["screens"] = merged.isEmpty ? nil : merged
        if raw.isEmpty { store.removeObject(forKey: name) }
        else if let data = try? JSONSerialization.data(withJSONObject: raw) { store.set(data, forKey: name) }
        else { return false }
        return true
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
