import TailRoveCore
import SwiftUI

struct MonitorOptions: Codable, Equatable {
    var profile: VideoProfile = .automatic
    var fps = 60
    var cap = 25
    var hdr = true
    var scaleToWindow = false
    var mode = PlaybackMode.balanced
    var reduceCovered = false

    init(_ options: ViewerOptions = ViewerOptions()) {
        profile = options.videoProfile
        fps = options.customFPS
        cap = options.bitrateCap
        hdr = options.allowHDR
        mode = options.mode
    }

    func applying(to options: ViewerOptions) -> ViewerOptions {
        var copy = options
        copy.videoProfile = profile
        copy.customFPS = fps
        copy.bitrateCap = cap
        copy.allowHDR = hdr
        copy.mode = mode
        return copy
    }

    static func key(_ host: String) -> String { ViewerOptions.key(host) + ".monitors" }
    private static func record(_ value: Any) -> Self? {
        guard let object = value as? [String: Any],
              let bytes = try? JSONSerialization.data(withJSONObject: object),
              let setting = try? JSONDecoder().decode(Self.self, from: bytes),
              StreamTarget.rates.contains(setting.fps), (1...50).contains(setting.cap) else { return nil }
        return setting
    }

    static func load(_ host: String, store: UserDefaults = .standard) -> [String: Self] {
        guard let data = store.data(forKey: key(host)),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return rows.compactMapValues(record)
    }

    // Edit only the selected display. Leave future records and unrecognized keys intact.
    static func save(_ setting: Self?, for host: String, display: String, store: UserDefaults = .standard) {
        let name = key(host)
        let original = store.object(forKey: name)
        let raw = (original as? Data).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var rows = raw ?? [:]
        let unreadable = original != nil && (raw == nil || rows[display].map { record($0) == nil } == true)
        if let setting {
            guard let data = try? JSONEncoder().encode(setting),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            rows[display] = (rows[display] as? [String: Any] ?? [:]).merging(fields) { _, new in new }
        } else {
            guard rows.removeValue(forKey: display) != nil else { return }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
        if unreadable { store.set(original, forKey: name + ".recovery") }
        if rows.isEmpty { store.removeObject(forKey: name) }
        else { store.set(data, forKey: name) }
    }

    // The cap follows the aspect ratio of the host. A 1:1 view needs native pixels.
    func captureEdge(pixels: CGSize, viewport: CGSize, actual: Bool) -> Int? {
        guard pixels.width > 0, pixels.height > 0 else { return nil }
        let long = max(pixels.width, pixels.height), short = min(pixels.width, pixels.height)
        var scale: CGFloat = 1
        if profile == .economy { scale = min(1, 1920 / long, 1080 / short) }
        if scaleToWindow && !actual && min(viewport.width, viewport.height) > 0 {
            let fit = min(viewport.width / pixels.width, viewport.height / pixels.height)
            scale = min(scale, ceil(fit * long / 64) * 64 / long)
        }
        let edge = max(320, Int(long * scale) / 2 * 2)
        return CGFloat(edge) < long ? edge : nil
    }
}

struct MonitorControls: View {
    @ObservedObject var model: VideoReadout
    private func setting<T>(_ field: WritableKeyPath<MonitorOptions,T>) -> Binding<T> {
        Binding(get: { model.displayOptions[keyPath: field] }, set: { value in
            var next = model.displayOptions
            next[keyPath: field] = value
            model.configureMonitor?(next, model.remembered)
        })
    }
    var body: some View {
        DisclosureGroup("Display preferences") {
            VStack(alignment: .leading, spacing: 7) {
                Toggle("Remember on this display", isOn: Binding(get: { model.remembered },
                    set: { model.configureMonitor?(model.displayOptions, $0) }))
                if model.profile == .custom {
                    Picker("Target FPS", selection: setting(\.fps)) {
                        ForEach(StreamTarget.rates, id: \.self) { Text("\($0)") }
                    }
                    Stepper("Cap · \(model.displayOptions.cap) Mbps", value: setting(\.cap), in: 1...50)
                }
                Toggle("Fit stream to window in Single view", isOn: setting(\.scaleToWindow))
                Toggle("Reduce bandwidth when covered", isOn: setting(\.reduceCovered))
                Toggle("Allow HDR on reconnect", isOn: setting(\.hdr))
                    .disabled(!model.remembered)
                Text("Low Data targets 30 FPS, 3 Mbps and up to 1080p. Capture size depends on host support.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
