import SwiftUI

private typealias ToolState<Value> = SwiftUI.State<Value>

// The title bar and the floating full-screen controls share labels and actions.
struct SessionToolbar: View {
    static let inset: CGFloat = 8
    static let height: CGFloat = 40
    let name: String
    let dimensions: CGSize
    let kind: DisplayKind
    let fullScreen: Bool
    let capture: CaptureMode.State
    enum Route: String {
        case lan = "LAN", tailscale = "Tail"
        var description: String { self == .lan ? "LAN" : "Tailscale" }
    }
    var route: Route = .tailscale
    @ObservedObject var readout: VideoReadout
    @ToolState private var showStats = false
    private var media: Route? { readout.value.mediaRoute.flatMap(Route.init(rawValue:)) }
    private var routeHelp: String {
        let path = media?.description ?? "Checking route"
        return "\(name) · Setup via \(route.description) · Media: \(path)"
    }
    @ObservedObject var playback: Playback
    @Environment(\.controlSize) private var controlSize
    private var narrow: Bool { controlSize == .mini }
    private var compact: Bool { narrow || controlSize == .small }
    private var spacing: CGFloat { narrow ? 2 : compact ? 6 : 8 }
    let shortcuts, toggle, disconnect: () -> Void

    private var resolution: String { "\(Int(dimensions.width)) × \(Int(dimensions.height))" }
    private var screenHelp: String {
        let type = kind == .physical ? "Physical display" : "TailRemote virtual display"
        return "\(type) on \(name) · \(resolution) pixels"
    }
    private var shortcutHelp: String {
        switch capture {
        case .off: return "Capture keyboard shortcuts for \(name) (\(Keyboard.captureShortcut))"
        case .active: return "Release keyboard shortcuts (\(Keyboard.captureShortcut))"
        case .paused: return "Shortcut capture paused. Turn off automatic capture (\(Keyboard.captureShortcut))"
        }
    }
    private var separator: some View {
        Rectangle().fill(.primary.opacity(0.18)).frame(width: 1, height: 16)
    }

    var body: some View {
        if fullScreen {
            HStack(spacing: spacing) {
                status
                separator
                buttons.padding(.leading, -5)
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .frame(height: Self.height)
            .fixedSize()
            .modifier(SessionGlass())
            .padding(Self.inset)
        } else {
            HStack(spacing: spacing) {
                buttons
                separator
                status
            }
            .padding(.horizontal, narrow ? 3 : 8)
            .fixedSize()
        }
    }

    private var status: some View {
        HStack(spacing: spacing) {
            HStack(spacing: compact ? 4 : 7) {
                if !narrow {
                    Circle().fill(readout.inputBlocked ? Color.orange : Color.green).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(verbatim: name).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: compact ? 56 : 100, alignment: .leading)
                }
                Text(verbatim: media?.rawValue ?? "…")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .padding(.horizontal, narrow ? 3 : 6).padding(.vertical, 2)
                    .background((media == .lan ? Color.green : media == nil ? .gray : .blue).opacity(0.18), in: Capsule())
                    .fixedSize()
            }
            .help(routeHelp)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(routeHelp)

            separator
            Menu {
                Button {
                    readout.chooseDisplay?(nil)
                } label: {
                    Label("Automatic", systemImage: readout.manual == nil ? "checkmark" : "display")
                }
                Divider()
                ForEach(Array(readout.displays.enumerated()), id: \.offset) { i, screen in
                    Button {
                        readout.chooseDisplay?(screen.id)
                    } label: {
                        let label = "\(screen.kind.rawValue) \(i + 1)" + (screen.primary == true ? " · Main" : "")
                        let size = screen.pixelWidth.flatMap { w in screen.pixelHeight.map { " · \(w) × \($0)" } }
                        Label(label + (size ?? ""), systemImage: screen.id == readout.manual ? "checkmark" : "display")
                    }
                }
            } label: {
                // AppKit's menu bridge displays only the first Text in its label.
                if narrow {
                    Text(verbatim: resolution).font(.system(size: 10).monospacedDigit())
                } else {
                    Label {
                        Text(verbatim: compact ? resolution : "\(kind.rawValue)  \(resolution)")
                            .font(.system(size: 12).monospacedDigit())
                    } icon: {
                        Image(systemName: kind == .physical ? "display" : "rectangle.on.rectangle")
                            .foregroundStyle(kind == .virtual ? Color.accentColor : .primary)
                    }
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .frame(width: narrow ? 78 : compact ? 115 : 172)
            .disabled(readout.displays.isEmpty)
            .help(screenHelp + " · Select a remote display")
            .accessibilityLabel(screenHelp)

            separator
            HStack(spacing: spacing) {
                metric(readout.value.decodeLabel, help: "Average decoding time per video frame on this Mac")
                separator
                metric(readout.value.fpsLabel, help: "Video frames decoded per second on this Mac")
                separator
                metric(readout.value.latencyLabel + " RTT", width: narrow ? 58 : 72,
                       help: "Network round-trip time to \(name) over the active WebRTC connection")
                separator
                metric(readout.value.bandwidthLabel, width: narrow ? 59 : 76,
                       help: "WebRTC bandwidth used by this session, download and upload combined")
            }
            .contentShape(Rectangle())
            .onTapGesture { showStats.toggle() }
            .popover(isPresented: $showStats, arrowEdge: .bottom) {
                Diagnostics(readout: readout, playback: playback, setup: route.description)
            }
        }
    }

    // Fixed slots keep the controls in place when the values change.
    private func metric(_ label: String, width: CGFloat? = nil, help: String) -> some View {
        Text(verbatim: label)
            .font(.system(size: narrow ? 10 : 12, weight: .medium).monospacedDigit())
            .foregroundStyle(.primary.opacity(0.85))
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: width ?? (narrow ? 39 : 48))
            .help(help + " · Click for connection details")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help)
            .accessibilityValue(label)
            .accessibilityAction(named: "Connection details") { showStats.toggle() }
    }

    private var buttons: some View {
        HStack(spacing: 3) {
            if playback.supportsGrab {
                ToolbarIcon(symbol: "headphones",
                            label: playback.settings.grab ? "Release Audio to \(name)" : "Grab Audio from \(name)",
                            selected: playback.settings.grab,
                            action: { playback.setGrab(!playback.settings.grab) })
            }
            ToolbarIcon(symbol: playback.settings.muted ? "speaker.slash.fill" :
                            playback.ready ? "speaker.wave.2.fill" : "ellipsis.circle",
                        label: playback.checking ? "Checking audio support" :
                            !playback.canToggle ? "Grab Audio to enable playback" :
                            playback.settings.muted ? "Unmute on this Mac" : "Mute on this Mac",
                        action: playback.toggle)
                .disabled(!playback.canToggle)
                .opacity(playback.canToggle ? 1 : 0.4)
                .accessibilityValue(playback.status)
            if fullScreen {
                ToolbarIcon(symbol: capture == .active ? "keyboard.fill" : "keyboard",
                            label: shortcutHelp, selected: capture == .active, action: shortcuts)
            }
            ToolbarIcon(symbol: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        label: fullScreen ? "Exit full screen" : "Enter full screen", action: toggle)
            ToolbarIcon(symbol: "power", label: "Disconnect from \(name)", destructive: true, action: disconnect)
        }
        .controlSize(fullScreen ? .regular : .small)
    }
}

private struct SessionGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque

    @ViewBuilder func body(content: Content) -> some View {
        if opaque {
            content.background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.25)))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        }
    }
}

private struct ToolbarIcon: View {
    @Environment(\.controlSize) private var controlSize
    let symbol, label: String
    var selected = false
    var destructive = false
    let action: () -> Void
    private typealias HoverState = SwiftUI.State<Bool>
    @HoverState private var hovered = false

    var body: some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            Image(systemName: symbol)
                .font(.system(size: controlSize == .small ? 13 : 14, weight: .semibold))
                .foregroundStyle(selected ? Color.white : destructive ? .red : .primary)
                .frame(width: controlSize == .small ? 26 : 30, height: controlSize == .small ? 26 : 30)
                .background {
                    Circle().fill(selected ? Color.accentColor :
                        (destructive ? Color.red : .primary).opacity(hovered ? 0.13 : 0))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

// Keep the native title bar, including window dragging and traffic-light behavior.
// The accessory occupies the space immediately after the window buttons.
@MainActor final class SessionTitleBar {
    static let minimumWidth: CGFloat = 560
    private static func controlSize(for width: CGFloat) -> ControlSize {
        width < 760 ? .mini : width < 920 ? .small : .regular
    }
    private weak var window: NSWindow?
    private let accessory = NSTitlebarAccessoryViewController()
    private let controls: NSHostingView<AnyView>
    private let visibility: NSWindow.TitleVisibility
    private let aspect: NSSize
    private let increments: NSSize
    private var video = CGSize.zero
    private var fittedSize: CGSize?
    private var controlSize = ControlSize.regular

    init(window: NSWindow, view: AnyView) {
        self.window = window
        visibility = window.titleVisibility
        aspect = window.contentAspectRatio
        increments = window.contentResizeIncrements
        controls = NSHostingView(rootView: view)
        controls.sizingOptions = [.intrinsicContentSize]
        controls.setFrameSize(controls.fittingSize)
        accessory.view = controls
        accessory.layoutAttribute = .left
        window.titleVisibility = .hidden
        window.addTitlebarAccessoryViewController(accessory)
    }

    func update(view: AnyView, video size: CGSize) {
        controlSize = Self.controlSize(for: window?.frame.width ?? 0)
        controls.rootView = AnyView(view.controlSize(controlSize))
        controls.frame.size.width = ceil(controls.fittingSize.width)
        guard size.width > 0, size.height > 0, video != size else { return }
        video = size
        fittedSize = nil
        // Let SwiftUI finish updating the window's minimum size and content insets.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.video == size else { return }
            self.fitVideo()
        }
    }

    func windowResized(view: @autoclosure () -> AnyView) {
        guard let window, controlSize != Self.controlSize(for: window.frame.width) else { return }
        update(view: view(), video: video)
    }

    func fitVideo() {
        guard let window, !window.styleMask.contains(.fullScreen), !window.inLiveResize,
              video.width > 0, video.height > 0, let screen = window.screen else { return }
        let frame = window.frame
        let layout = window.contentLayoutRect
        let chrome = frame.height - layout.height
        let available = screen.visibleFrame
        let ratio = video.width / video.height
        // A full-size content view includes the title bar in its aspect ratio.
        // Use the unobscured area for the final fit in either window style.
        if abs(window.contentRect(forFrameRect: frame).height - layout.height) < 0.5 {
            window.contentAspectRatio = video
        }
        // A vertical edge drag should resize the width too, not undo the drag.
        let vertical = fittedSize?.width == layout.width && fittedSize?.height != layout.height
        let preferred = vertical ? layout.height * ratio : layout.width
        let width = max(Self.minimumWidth, min(preferred, available.width, (available.height - chrome) * ratio)).rounded()
        let height = min((width / ratio).rounded() + chrome, available.height)
        var target = frame
        target.size = NSSize(width: width, height: height)
        target.origin.x = min(frame.minX, available.maxX - width)
        target.origin.y = max(available.minY, frame.maxY - height)
        if target.size != frame.size { window.setFrame(target, display: true) }
        fittedSize = window.contentLayoutRect.size
    }

    func restore() {
        guard let window else { return }
        self.window = nil
        if let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        window.titleVisibility = visibility
        if aspect.width > 0 && aspect.height > 0 {
            window.contentAspectRatio = aspect
        } else {
            window.contentResizeIncrements = increments
        }
    }
}
