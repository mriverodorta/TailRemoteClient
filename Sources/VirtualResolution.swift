import TailRoveCore
import SwiftUI

enum VirtualResolution: Codable, Equatable {
    case main, local, fixed(ScreenMode)

    func resolve(_ rows: [Host.Display], local: ScreenMode?) -> ScreenMode? {
        switch self {
        case .main:
            let physical = rows.filter { $0.kind == .physical }
            guard let panel = physical.first(where: { $0.primary == true }) ?? physical.first else { return nil }
            return ScreenMode(panel)
        case .local: return local
        case .fixed(let mode): return mode
        }
    }

    var title: String {
        switch self {
        case .main: "Match main display"
        case .local: "Match local monitor"
        case .fixed(let mode): "\(mode.width) × \(mode.height)"
        }
    }
}

// Keep incomplete edits out of the saved preferences and the network request.
struct ResolutionDraft {
    static let presets = [(1280, 720), (1440, 900), (1600, 900), (1920, 1080),
                          (1920, 1200), (2560, 1440), (2560, 1600), (3440, 1440), (3840, 2160)]
    var match: VirtualResolution?
    var custom = false
    var width, height: String
    var retina: Bool

    init(_ selection: VirtualResolution, mode: ScreenMode?) {
        if case .fixed = selection { match = nil } else { match = selection }
        width = mode.map { String($0.width) } ?? ""
        height = mode.map { String($0.height) } ?? ""
        retina = mode?.hiDPI == true
    }

    var choice: VirtualResolution? {
        if let match { return match }
        guard let w = Int(width), let h = Int(height),
              let mode = try? ScreenMode(size: CGSize(width: w, height: h), scale: retina ? 2 : 1) else { return nil }
        return .fixed(mode)
    }
}

struct ResolutionControl: View {
    @Binding var draft: ResolutionDraft
    let main, local: ScreenMode?
    let editCustom: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                if let main {
                    Button("Main · " + main.label) { draft = ResolutionDraft(.main, mode: main) }
                }
                if let local {
                    Button("Local · " + local.label) { draft = ResolutionDraft(.local, mode: local) }
                }
                Divider()
                ForEach(ResolutionDraft.presets.indices, id: \.self) { index in
                    let (w, h) = ResolutionDraft.presets[index]
                    Button(String(w) + " × " + String(h)) {
                        draft.match = nil
                        draft.custom = false
                        draft.width = String(w)
                        draft.height = String(h)
                    }
                }
                Divider()
                Button("Custom…") {
                    editCustom()
                    draft.match = nil
                    draft.custom = true
                }
            } label: {
                Text(verbatim: draft.custom ? "Custom" : draft.choice?.title ?? "Resolution")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("Virtual display resolution")
            .accessibilityValue(draft.choice?.title ?? "Custom")
            Toggle("Retina", isOn: Binding(get: { draft.retina }, set: { enabled in
                draft.match = nil
                draft.retina = enabled
            }))
            .help("Render twice the width and height while keeping the same desktop size.")
        }
        if draft.custom {
            HStack(spacing: 6) {
                TextField("Width", text: $draft.width).accessibilityLabel("Virtual display width")
                Text("×").foregroundStyle(.secondary)
                TextField("Height", text: $draft.height).accessibilityLabel("Virtual display height")
                Text("points").foregroundStyle(.secondary)
            }.textFieldStyle(.roundedBorder)
        }
    }
}
