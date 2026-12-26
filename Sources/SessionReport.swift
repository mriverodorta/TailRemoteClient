import TailRoveCore
import SwiftUI

// Never serialize the server response or an arbitrary error in a support report.
enum SessionReport {
    enum Event: String {
        case retry, pathChange, stalled, rendererReset, fallback, timeout, denied, conflict, connection, media, metadata
    }
    static var clientBuild: String {
        #if PUBLIC_RELEASE
        version(GitHubRelease.installed)
        #else
        "Development build \(ViewerUpdate.build)"
        #endif
    }

    static func version(_ raw: String?) -> String {
        guard let raw, raw.utf8.count <= 32, ReleaseVersion(raw) != nil else { return "unknown" }
        return raw
    }

    static func change(_ current: Int?, _ previous: Int?) -> String {
        guard let current, let previous, previous >= 0, current >= previous else { return "—" }
        return String(current - previous)
    }

    struct Coverage {
        var measured = 0.0, idle = 0.0, stalled = 0.0, frames = 0.0
        let elapsed: Double
        var missing: Double { max(0, elapsed - measured) }
        var sufficient: Bool { measured >= 24 && measured >= elapsed * 0.8 }
        init(_ samples: [VideoPerformance], start: Double) {
            var prior = start
            for sample in samples where sample.sampledAt > prior {
                let duration = sample.sampledAt - prior
                prior = sample.sampledAt
                // Don't extrapolate a single snapshot across a sleeping Mac.
                guard duration <= 2.5, let fps = sample.fps, fps.isFinite, fps >= 0 else { continue }
                measured += duration
                frames += fps * duration
                if sample.idle { idle += duration }
                else if sample.stalled || (fps == 0 && sample.traffic) { stalled += duration }
            }
            elapsed = prior - start
        }
        var description: String {
            let rate = measured > 0 ? String(format: "%.2f", frames / measured) : "—"
            return String(format: "Measured %.1f s · idle %.1f s · stalled %.1f s · missing %.1f s", measured, idle, stalled, missing)
                + "\nTime-weighted decoded FPS including pauses \(rate)"
        }
    }

    static func summary(_ history: [VideoPerformance], start: Double? = nil) -> String {
        let active = history.filter { !$0.idle && !$0.resumed && ($0.fps ?? 0) > 0 }
        func average(_ values: [Double?]) -> String {
            let numbers = values.compactMap { $0 }.filter(\.isFinite)
            guard !numbers.isEmpty else { return "—" }
            return String(format: "%.2f", numbers.reduce(0, +) / Double(numbers.count))
        }
        let coverage = Coverage(history, start: start ?? history.first?.sampledAt ?? 0)
        let observed = history.filter { !$0.idle && !$0.resumed }
        return """
        \(coverage.description)
        Active samples \(active.count) / \(history.count)
        Active decoded / displayed FPS \(average(active.map(\.fps))) / \(average(active.map(\.displayedFPS)))
        Mean RTT \(average(observed.map(\.rttMS))) ms · loss \(average(observed.map(\.loss)))%
        Mean decode \(average(active.map(\.decodeMS))) ms · traffic \(average(active.map(\.mbps))) Mbps
        Largest delivery gap \(average([observed.compactMap(\.maxGap).max()])) ms
        """
    }
}

extension VideoReadout {
    func event(_ event: SessionReport.Event) {
        events.append(event)
        if events.count > 16 { events.removeFirst() }
    }
    func report(lan: Bool, audio: Playback) -> String {
        let codec: String = ["H264","H265","HEVC","VP8","VP9","AV1"].first { $0 == value.codec?.uppercased() } ?? "unknown"
        let route: String = ["LAN","Tail"].first { $0 == value.mediaRoute } ?? "unknown"
        let source = displays.first { $0.id == activeDisplay }?.pixelSize ?? "unknown"
        let target = streamTarget?.label ?? "unknown"
        let requested = captureEdge.map { "long edge ≤ \($0) px" } ?? "native up to codec limits"
        let previous = history.dropLast().last
        let gaps = [value.p95Gap, value.maxGap].map { $0.map { String(format: "%.1f", $0) } ?? "—" }
        let reason: String = ["Network congestion","Decoder load","Presentation load","Background bandwidth limit"]
            .first { $0 == rateNote } ?? "—"
        let changes = events.map(\.rawValue).joined(separator: ", ")
        return """
        TailRove \(SessionReport.clientBuild) · Server \(SessionReport.version(serverVersion))
        Setup \(lan ? "LAN" : "HTTPS") · Media \(route) · \(codec) · \(color?.rawValue ?? "—")
        Native \(source) · Requested \(requested)
        Delivered \(Int(raster.width)) × \(Int(raster.height))
        \(profile.rawValue) · \(target) · \(mode.rawValue)
        \(SessionReport.summary(history))
        Last delivery p95 / max \(gaps.joined(separator: " / ")) ms
        Latest stream / render drops \(SessionReport.change(value.dropped,previous?.dropped)) / \(SessionReport.change(value.rendererDrops,previous?.rendererDrops))
        Pressure \(reason) · Audio \(audio.ready ? (audio.settings.muted ? "muted" : "playing") : "off")
        Events \(changes.isEmpty ? "none" : changes)
        """
    }
}

struct ReportPreview: View {
    let text: String
    @ViewState private var copied = false
    var body: some View {
        VStack(alignment: .leading) {
            Text(verbatim: text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            Button(copied ? "Copied to this Mac" : "Copy Diagnostics") {
                let board = NSPasteboard.general
                board.prepareForNewContents(with: .currentHostOnly)
                copied = board.setString(text, forType: .string)
            }
        }.onChange(of: text) { copied = false }
    }
}

struct ServerNotice: View {
    let info: Host.Update
    var body: some View {
        if let state = info.state, ["available","downloading","verifying","installing","error"].contains(state) {
            DisclosureGroup("Server update · " + state.capitalized) {
                VStack(alignment: .leading, spacing: 5) {
                    if let version = info.available { Text(verbatim: "Server " + version).bold() }
                    if let amount = info.progress { ProgressView(value: amount) }
                    if let notes = info.notes { Text(verbatim: notes).font(.caption).fixedSize(horizontal: false, vertical: true) }
                    Text("Manage updates on the remote Mac.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
