import TailRoveCore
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
    @Published var transferRoute: String?
    @Published var routeNote: String?
    var toolbarBandwidth: String {
        guard layout == .combined && !isAdditional else { return value.bandwidthLabel }
        return VideoPerformance(mbps: totalMbps).bandwidthLabel
    }
    @Published var history = [VideoPerformance]()
    @Published var mode = PlaybackMode.balanced
    @Published var serverVersion: String?
    @Published var serverUpdate: Host.Update?
    var events: [SessionReport.Event] = []
    @Published var color: StreamColor?
    @Published var syncedAudio = false
    @Published var profile = VideoProfile.automatic
    @Published var actualPixels = false {
        didSet { desktop?.resetViewport() }
    }
    @Published var pinToolbar = false {
        didSet { (desktop?.superview as? OverlaySurface)?.setPinned(pinToolbar) }
    }
    @Published var showHUD = false { didSet { desktop?.updateHUD() } }
    @Published var displayOptions = MonitorOptions()
    @Published var remembered = false
    @Published var sizeNote: String?
    @Published var colorNote: String?
    var configureMonitor: ((MonitorOptions, Bool) -> Void)?
    var setProfile: ((VideoProfile) -> Void)?
    @Published var streamTarget: StreamTarget?
    @Published var encoderStats: EncoderStats?
    @Published var retryRate: (() -> Void)?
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

    private struct BenchmarkContext: Equatable {
        let display: String?
        let raster: CGSize
        let profile: VideoProfile
        let route: String
    }
    private var benchmarkContext: BenchmarkContext?
    private var mixedBenchmark = false
    @Published var benchmarkStart: TimeInterval? {
        didSet { benchmarkContext = nil; mixedBenchmark = false }
    }
    @Published var benchmarkResult: String?
    @Published var captureEdge: Int?
    // Only anonymized measurements survive a reconnect. Nothing goes to disk.
    private static var priorBenchmark: String?

    func record(_ sample: VideoPerformance, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var next = sample
        next.sampledAt = now
        value = next
        if showHUD { desktop?.updateHUD() }
        if history.count >= 60 { history.removeFirst() }
        history.append(next)
        guard let start = benchmarkStart else { return }
        let route = SessionToolbar.Route(rawValue: next.mediaRoute ?? "")?.description ?? "Unknown"
        let current = BenchmarkContext(display: activeDisplay, raster: raster, profile: profile, route: route)
        if let benchmarkContext, benchmarkContext != current { mixedBenchmark = true }
        benchmarkContext = current
        guard now - start >= 30 else { return }
        let samples = history.filter { $0.sampledAt >= start }
        let summary = SessionReport.summary(samples, start: start)
        if !SessionReport.Coverage(samples, start: start).sufficient {
            benchmarkResult = "Incomplete benchmark · Retry with continuous video.\n" + summary
        } else if mixedBenchmark {
            benchmarkResult = "Mixed benchmark · Route, display, resolution or profile changed. Repeat for comparison.\n" + summary
        } else {
            let result = "\(route) · \(profile.rawValue) · \(Int(raster.width)) × \(Int(raster.height))\n" + summary
            benchmarkResult = "Benchmark\n" + result + (Self.priorBenchmark.map { "\nPrior benchmark\n" + $0 } ?? "")
            Self.priorBenchmark = result
        }
        benchmarkStart = nil
    }

    func reset() {
        benchmarkStart = nil
        benchmarkResult = nil
        captureEdge = nil
        actualPixels = false
        pinToolbar = false
        showHUD = false
        value = VideoPerformance()
        children = []
        totalMbps = nil
        raster = .zero
        routeNote = nil
        transferRoute = nil
        history.removeAll()
        serverUpdate = nil
        serverVersion = nil
        color = nil
        syncedAudio = false
        serverFPS = nil
        profile = .automatic
        configureMonitor = nil
        remembered = false
        displayOptions = MonitorOptions()
        sizeNote = nil
        colorNote = nil
        setProfile = nil
        retryRate = nil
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
    @DiagnosticState private var snapshot: String?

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
            DisclosureGroup("Viewing options") {
                VStack(alignment: .leading) {
                    Toggle("Actual pixels · Option-scroll to pan", isOn: $readout.actualPixels)
                        .disabled(readout.layout == .combined)
                    if readout.actualPixels { Button("Reset to Fit · ⌃⌥⌘0") { readout.actualPixels = false } }
                    Toggle("Pin full-screen toolbar", isOn: $readout.pinToolbar)
                    Toggle("Show compact statistics", isOn: $readout.showHUD)
                }
            }
            if readout.configureMonitor != nil { MonitorControls(model: readout) }
            if readout.setProfile != nil {
                Picker("This stream", selection: Binding(get: { readout.profile }, set: { readout.setProfile?($0) })) {
                    ForEach(VideoProfile.allCases, id: \.self) { Text($0.rawValue) }
                }.help("Choose Remember on this display to keep the stream settings.")
            }
            VStack(spacing: 6) {
                row("TailRemote Server", readout.serverVersion)
                if let info = readout.serverUpdate { ServerNotice(info: info) }
                row("Session setup", setup)
                row("Media route", data.mediaRoute)
                row("Clipboard and file requests", readout.transferRoute)
                if let path = readout.encoderStats?.route, data.mediaRoute == "Tail" { row("Tailscale path", path) }
                if let hz = readout.displays.first(where: { $0.id == readout.activeDisplay })?.refreshRate, hz > 0 {
                    row("Remote refresh", String(format: "%.0f Hz", hz))
                }
                if let target = readout.streamTarget { row("Requested", target.label) }
                if let note = readout.sizeNote { Text(note).font(.caption) }
                if let note = readout.colorNote { Text(note).font(.caption) }
                if let note = readout.rateNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                if let retry = readout.retryRate { Button("Retry rate change", action: retry) }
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
                let prior = readout.history.dropLast().last
                row("Last interval · drops", SessionReport.change(data.dropped, prior?.dropped) + " / " +
                    SessionReport.change(data.rendererDrops, prior?.rendererDrops))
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
            DisclosureGroup("Diagnostics and benchmark") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Use the same motion for 30 seconds on each connection. RTT measures network round trips only.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    if let start = readout.benchmarkStart {
                        ProgressView(value: min(30, max(0, data.sampledAt - start)), total: 30)
                        Button("Cancel benchmark") { readout.benchmarkStart = nil }
                    } else {
                        Button("Start 30-second benchmark") {
                            snapshot = nil
                            readout.benchmarkResult = nil
                            readout.benchmarkStart = ProcessInfo.processInfo.systemUptime
                        }
                    }
                    Button("Preview Diagnostics") {
                        snapshot = readout.report(lan: setup == "LAN", audio: playback)
                    }
                    if let report = snapshot ?? readout.benchmarkResult { ReportPreview(text: report) }
                    if snapshot != nil, readout.benchmarkResult != nil {
                        Button("Show benchmark") { snapshot = nil }
                    }
                }.onChange(of: ObjectIdentifier(readout)) { snapshot = nil }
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
