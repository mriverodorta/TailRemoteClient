import SwiftUI
import Charts
private typealias DiagnosticState<Value> = SwiftUI.State<Value>

@MainActor final class VideoReadout: ObservableObject {
    @Published var value = VideoPerformance()
    @Published var history = [VideoPerformance]()
    @Published var mode = PlaybackMode.balanced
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
    var createdVirtual: (() -> Bool)?
    var extensionTarget: (() -> ExtensionTarget?)?
    var extendDesktop: ((DisplayLayout) -> Void)?
    var selectLayout: ((DisplayLayout) -> Void)?
    var saveScreens: ((DisplaySettings) -> Bool)?
    var refreshArrangement: (() async -> Void)?
    var selectorVisible = false
    var toolbarBusy: Bool { selectorVisible || diagnosticsVisible }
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
        history.removeAll()
        serverFPS = nil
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
        createdVirtual = nil
        extensionTarget = nil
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
            Label("Connection details", systemImage: "waveform.path.ecg").font(.headline)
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
            VStack(spacing: 6) {
                row("Session setup", setup)
                row("Media route", data.mediaRoute)
                row("Video codec", data.codec)
                row("Renderer", data.metal ? "Metal fallback" : "AVFoundation")
                row("Delivery gap · p95 / max", data.p95Gap.flatMap { p95 in
                    data.maxGap.map { String(format: "%.1f / %.1f ms", p95, $0) }
                })
                row("Scheduled gap · p95 / max", data.scheduledP95.flatMap { p95 in
                    data.scheduledMax.map { String(format: "%.1f / %.1f ms", p95, $0) }
                })
                row("Host average", readout.serverFPS.map { String(format: "%.1f FPS", $0) })
                row("Decoded", data.fpsLabel)
                row("Displayed", data.displayedFPS.map { String(format: "%.0f FPS", $0) })
                row("Decoding", data.decodeLabel)
                row("Presentation buffer", data.metal ? nil : data.delayMS.map { String(format: "%.1f ms", $0) })
                row("Network round trip", data.latencyLabel)
                row("Jitter", data.jitterMS.map { String(format: "%.1f ms", $0) })
                row("Packet loss", data.loss.map { String(format: "%.2f%%", $0) })
                row("Stream / renderer drops", "\(data.dropped.map(String.init) ?? "—") / \(data.rendererDrops.map(String.init) ?? "—")")
                row("WebRTC freezes", data.freezes.map(String.init))
                row("Bandwidth", data.bandwidthLabel)
                row("Audio", playback.status.isEmpty ? "Off" : playback.status)
            }.font(.callout)
            Divider()
            Picker("Playback", selection: Binding(get: { readout.mode }, set: { readout.changeMode?($0) })) {
                ForEach(PlaybackMode.allCases, id: \.self) { Text($0.rawValue) }
            }
            Text(readout.mode.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18).frame(width: 324)
        .task {
            readout.diagnosticsVisible = true
            defer { readout.diagnosticsVisible = false }
            while !Task.isCancelled {
                await readout.refreshHost?()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}
