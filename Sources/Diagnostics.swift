import SwiftUI
import Charts
private typealias DiagnosticState<Value> = SwiftUI.State<Value>

enum VirtualDisplayAction {
    case add(VirtualResolution)
    case resize(Host.Display, VirtualResolution)
    case remove(Host.Display)
}

@MainActor final class VideoReadout: ObservableObject {
    @Published var value = VideoPerformance()
    @Published var children = [VideoReadout]()
    @Published var totalMbps: Double?
    @Published var raster = CGSize.zero
    @Published var routeNote: String?
    var toolbarBandwidth: String {
        guard layout == .combined && !isAdditional else { return value.bandwidthLabel }
        return VideoPerformance(mbps: totalMbps).bandwidthLabel
    }
    @Published var history = [VideoPerformance]()
    @Published var mode = PlaybackMode.balanced
    @Published var serverVersion: String?
    @Published var color: StreamColor?
    @Published var syncedAudio = false
    @Published var profile = VideoProfile.automatic
    var setProfile: ((VideoProfile) -> Void)?
    @Published var streamTarget: StreamTarget?
    @Published var encoderStats: EncoderStats?
    @Published var rateNote: String?
    @Published var serverFPS: Double?
    @Published var stalled = false
    @Published var switching = false
    @Published var rendererBlocked = false
    var inputBlocked: Bool { stalled || switching || rendererBlocked }
    @Published var displays = [Host.Display]()
    @Published var manual: String?
    @Published var activeDisplay: String?
    @Published var screenSettings = DisplaySettings()
    @Published var arrangement = [String: CGPoint]()
    @Published var layout = DisplayLayout.single
    @Published var preparing = false
    @Published var streamCount = 1
    @Published var extensionAlive = false
    var isAdditional = false
    @Published var companionNote: String?
    var reconnectDisplay: (() -> Void)?
    var managePhysical: ((Host.Display, ScreenMode?) -> Void)?
    @Published var wakePeers = [Host.WakePeer]()
    var wake: ((Host.WakePeer) -> Void)?
    var manageVirtual: ((VirtualDisplayAction) -> Void)?
    var createdVirtual: (() -> Bool)?
    var extensionTarget: (() -> ExtensionTarget?)?
    var canManageVirtual: ((Host.Display) -> Bool)?
    var extendDesktop: ((DisplayLayout, VirtualResolution) -> Void)?
    var selectLayout: ((DisplayLayout) -> Void)?
    var saveScreens: ((DisplaySettings) -> Bool)?
    var refreshArrangement: (() async -> Void)?
    var selectorVisible = false
    var toolbarBusy: Bool { selectorVisible || diagnosticsVisible }
    weak var desktop: DesktopView?
    var chooseDisplay: ((String?) -> Void)?
    var changeMode: ((PlaybackMode) -> Void)?
    var refreshHost: (() async -> Void)?
    var diagnosticsVisible = false

    func record(_ sample: VideoPerformance, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var next = sample
        next.sampledAt = now
        value = next
        if history.count >= 60 { history.removeFirst() }
        history.append(next)
    }

    func reset() {
        value = VideoPerformance()
        children = []
        totalMbps = nil
        raster = .zero
        routeNote = nil
        history.removeAll()
        serverVersion = nil
        color = nil
        syncedAudio = false
        serverFPS = nil
        profile = .automatic
        setProfile = nil
        streamTarget = nil
        rateNote = nil
        encoderStats = nil
        stalled = false
        switching = false
        rendererBlocked = false
        manual = nil
        activeDisplay = nil
        screenSettings = DisplaySettings()
        arrangement = [:]
        layout = .single
        streamCount = 1
        extensionAlive = false
        preparing = false
        isAdditional = false
        companionNote = nil
        reconnectDisplay = nil
        managePhysical = nil
        wakePeers = []
        wake = nil
        manageVirtual = nil
        createdVirtual = nil
        extensionTarget = nil
        canManageVirtual = nil
        extendDesktop = nil
        selectLayout = nil
        saveScreens = nil
        refreshArrangement = nil
        selectorVisible = false
        displays = []
        chooseDisplay = nil
        changeMode = nil
        refreshHost = nil
        diagnosticsVisible = false
    }
}

struct Diagnostics: View {
    @ObservedObject var readout: VideoReadout
    @ObservedObject var playback: Playback
    let setup: String
    @DiagnosticState private var selection = ""

    var body: some View {
        let streams = [readout] + readout.children
        let selected = streams.first { $0.activeDisplay == selection } ?? readout
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Label("Connection details", systemImage: "waveform.path.ecg").font(.headline)
                if streams.count > 1 {
                    Picker("Display", selection: Binding(get: { selected.activeDisplay ?? "" }, set: { selection = $0 })) {
                        ForEach(Array(streams.enumerated()), id: \.offset) { index, stream in
                            let title = readout.displays.first { $0.id == stream.activeDisplay }?.title ?? "Reconnecting"
                            Text("\(index + 1) · \(title)").tag(stream.activeDisplay ?? "")
                        }
                    }
                    LabeledContent("All displays", value: VideoPerformance(mbps: readout.totalMbps).bandwidthLabel)
                }
                if let note = readout.routeNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                StreamDetails(readout: selected, playback: playback, setup: setup)
            }.padding(16)
        }.frame(width: 366, height: min(700, (NSScreen.main?.visibleFrame.height ?? 800) - 140))
    }
}

private struct StreamDetails: View {
    @ObservedObject var readout: VideoReadout
    @ObservedObject var playback: Playback
    let setup: String
    @DiagnosticState private var chart = 0

    private var data: VideoPerformance { readout.value }
    private var history: [(time: Double, value: Double)] {
        let end = readout.history.last?.sampledAt ?? 0
        return readout.history.compactMap { sample in
            let v = [sample.rttMS, sample.fps, sample.mbps][chart]
            return v.map { (sample.sampledAt - end, $0) }
        }
    }

    private func row(_ name: String, _ value: String?) -> some View {
        LabeledContent(name) { Text(value ?? "—").foregroundStyle(.primary).monospacedDigit() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("History", selection: $chart) {
                Text("RTT · ms").tag(0)
                Text("FPS").tag(1)
                Text("Mbps").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            Chart(history, id: \.time) { point in
                LineMark(x: .value("Seconds from latest", point.time), y: .value("Reading", point.value))
                    .foregroundStyle(Color.accentColor)
                AreaMark(x: .value("Seconds from latest", point.time), y: .value("Reading", point.value))
                    .foregroundStyle(LinearGradient(colors: [.accentColor.opacity(0.24), .clear],
                                                    startPoint: .top, endPoint: .bottom))
            }
            .chartXAxis(.hidden).chartXScale(domain: min(-59.0, history.first?.time ?? 0)...0.0).frame(height: 86)
            if readout.setProfile != nil {
                Picker("This stream", selection: Binding(get: { readout.profile }, set: { readout.setProfile?($0) })) {
                    ForEach(VideoProfile.allCases, id: \.self) { Text($0.rawValue) }
                }.help("For this session only. Edit custom caps and future defaults in Settings.")
            }
            VStack(spacing: 6) {
                row("TailRemote Server", readout.serverVersion)
                row("Session setup", setup)
                row("Media route", data.mediaRoute)
                if let path = readout.encoderStats?.route, data.mediaRoute == "Tail" { row("Tailscale path", path) }
                if let hz = readout.displays.first(where: { $0.id == readout.activeDisplay })?.refreshRate, hz > 0 {
                    row("Remote refresh", String(format: "%.0f Hz", hz))
                }
                if let target = readout.streamTarget { row("Requested", target.label) }
                if let note = readout.rateNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                if let stats = readout.encoderStats {
                    if let name = stats.encoderImplementation { row("Encoder", name) }
                    if let ms = stats.avgEncodeMs { row("Encoding", String(format: "%.2f ms", ms)) }
                    if let hdr = stats.hdr { row("Host HDR", hdr ? "On" : "Off") }
                }
                row("Native pixels", readout.displays.first { $0.id == readout.activeDisplay }?.pixelSize)
                row("Delivered pixels", readout.raster == .zero ? nil : "\(Int(readout.raster.width)) × \(Int(readout.raster.height))")
                if readout.stalled { row("Video", "Waiting for frames") }
                else if data.idle { row("Video", "Idle · host frames unchanged") }
                else if data.resumed { row("Video", "Resumed · gap includes idle") }
                row("Video codec", data.codec)
                row("Stream color", readout.color?.rawValue)
                if readout.syncedAudio { row("Audio sync", "Shared WebRTC stream") }
                row("Renderer", data.metal ? "Metal fallback" : "AVFoundation")
                row("Delivery · p95 / raw max", data.p95Gap.flatMap { p95 in
                    data.maxGap.map { String(format: "%.1f / %.1f ms", p95, $0) }
                })
                row("Scheduled gap · p95 / max", data.scheduledP95.flatMap { p95 in
                    data.scheduledMax.map { String(format: "%.1f / %.1f ms", p95, $0) }
                })
                row("Host average", (readout.encoderStats?.framesPerSecond ?? readout.serverFPS).map { String(format: "%.1f FPS", $0) })
                row("Decoded", data.fpsLabel)
                row("Displayed", data.displayedFPS.map { String(format: "%.0f FPS", $0) })
                row("Decoding", data.decodeLabel)
                row("Presentation buffer", data.metal ? nil : data.delayMS.map { String(format: "%.1f ms", $0) })
                row("Network round trip", data.latencyLabel)
                row("Jitter", data.jitterMS.map { String(format: "%.1f ms", $0) })
                row("Packet loss", data.loss.map { String(format: "%.2f%%", $0) })
                row("Stream / renderer drops", "\(data.dropped.map(String.init) ?? "—") / \(data.rendererDrops.map(String.init) ?? "—")")
                row("WebRTC freezes", data.freezes.map(String.init))
                row("This stream", data.bandwidthLabel)
                row("Audio", playback.status.isEmpty ? "Off" : playback.status)
            }.font(.callout)
            Divider()
            if !readout.wakePeers.isEmpty {
                Menu("Wake a computer on the remote network") {
                    ForEach(readout.wakePeers) { peer in
                        Button("Wake " + peer.name) { readout.wake?(peer) }
                    }
                }
            }
            Picker("Playback", selection: Binding(get: { readout.mode }, set: { readout.changeMode?($0) })) {
                ForEach(PlaybackMode.allCases, id: \.self) { Text($0.rawValue) }
            }
            Text(readout.mode.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: ObjectIdentifier(readout)) {
            readout.diagnosticsVisible = true
            defer { readout.diagnosticsVisible = false }
            while !Task.isCancelled {
                await readout.refreshHost?()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}
