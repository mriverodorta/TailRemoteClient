import Foundation

struct FrameIntervals {
    private var previous: Double?
    private var gaps = [Double]()
    private var maximum = 0.0
    mutating func record(_ time: Double) {
        defer { previous = time }
        guard let previous, time > previous else { return }
        let gap = (time - previous) * 1000
        maximum = max(maximum, gap)
        if gaps.count < 240 { gaps.append(gap) }
    }
    mutating func take() -> (Double, Double)? {
        guard !gaps.isEmpty else { return nil }
        gaps.sort()
        defer { gaps.removeAll(keepingCapacity: true); maximum = 0 }
        return (gaps[(95 * gaps.count - 1) / 100], maximum)
    }
}

// Sparse desktops can stop sending video. Require repeated independent
// failures before suspending input on a completely quiet video channel.
struct StreamHealth {
    private(set) var idle = false
    private var misses = 0
    private var encoded: Int?
    mutating func check(_ host: Host?, session: String) -> Bool {
        idle = false
        guard let host else { return false } // A status timeout cannot prove session loss.
        guard let sessions = host.sessions else { misses = 0; return false }
        guard let stream = sessions.first(where: { $0.id == session }) else {
            misses += 1
            return misses >= 2
        }
        misses = 0
        defer { encoded = stream.framesEncoded }
        // A live encoder advancing while video packets and decoded frames
        // both stand still distinguishes a broken media path from idle.
        guard let encoded, let current = stream.framesEncoded else { return false }
        idle = current == encoded
        return current > encoded
    }
}

// A visible, actively decoding stream must also make progress at the
// presentation layer. Ignore unsupported counters, hidden windows and idle video.
struct PresentationHealth {
    enum Action { case wait, recovered, flush, reconnect }
    private var flat = 0
    mutating func check(_ sample: VideoSample?, since previous: VideoSample?, visible: Bool) -> Action {
        guard visible, let sample, let previous, sample.stream == previous.stream,
              !sample.metal, let now = sample.displayed, let before = previous.displayed,
              now >= before else { flat = 0; return .wait }
        if now > before { flat = 0; return .recovered }
        guard sample.frames > previous.frames else { flat = 0; return .wait }
        flat += 1
        if flat == 3 { return .flush }
        return flat >= 6 ? .reconnect : .wait
    }
}

// WebRTC reports cumulative per-stream counters. Compare adjacent samples
// so startup, earlier resolutions and old sessions don't skew the readout.
struct VideoSample {
    let stream: String
    let timestamp: TimeInterval
    let frames: Int
    let decodeSeconds: Double?
    var path: String?
    var roundTripSeconds: Double?
    var receivedBytes: UInt64?
    var sentBytes: UInt64?
    var codec: String?
    var mediaRoute: String?
    var jitter: Double?
    var packets: Int?
    var lost: Int?
    var dropped: Int?
    var freezes: Int?
    var displayed: Int?
    var rendererDrops: Int?
    var queuedDelay: Double?
    var p95Gap, maxGap: Double?
    var scheduledP95, scheduledMax: Double?
    var metal = false

    func performance(since previous: VideoSample?) -> VideoPerformance {
        guard let previous, stream == previous.stream, frames >= previous.frames,
              timestamp > previous.timestamp else { return VideoPerformance() }
        let count = frames - previous.frames
        let fps = Double(count) / (timestamp - previous.timestamp)
        var milliseconds: Double?
        if count > 0, let decodeSeconds, let earlier = previous.decodeSeconds,
           decodeSeconds.isFinite, earlier.isFinite, decodeSeconds >= earlier {
            milliseconds = (decodeSeconds - earlier) * 1000 / Double(count)
        }
        var result = VideoPerformance(decodeMS: milliseconds, fps: fps)
        result.pathChanged = path != nil && previous.path != nil && path != previous.path
        if let packets, let prior = previous.packets { result.traffic = packets > prior }
        if let roundTripSeconds, roundTripSeconds.isFinite, roundTripSeconds >= 0 {
            result.rttMS = roundTripSeconds * 1000
        }
        // ICE can change paths during a call. Never subtract unrelated counters.
        if let path, previous.path == path,
           let receivedBytes, let rx = previous.receivedBytes, receivedBytes >= rx,
           let sentBytes, let tx = previous.sentBytes, sentBytes >= tx {
            let bytes = Double(receivedBytes - rx) + Double(sentBytes - tx)
            result.mbps = bytes * 8 / (timestamp - previous.timestamp) / 1_000_000
        }
        result.p95Gap = p95Gap
        result.maxGap = maxGap
        if !metal {
            result.scheduledP95 = scheduledP95
            result.scheduledMax = scheduledMax
        }
        result.metal = metal
        result.codec = codec
        result.mediaRoute = mediaRoute
        result.jitterMS = jitter.map { $0 * 1000 }
        result.delayMS = queuedDelay.map { $0 * 1000 }
        result.dropped = dropped
        result.freezes = freezes
        result.rendererDrops = rendererDrops
        if let displayed, let before = previous.displayed, displayed >= before {
            result.displayedFPS = Double(displayed - before) / (timestamp - previous.timestamp)
        }
        if let packets, let before = previous.packets, packets >= before,
           let lost, let prior = previous.lost {
            let missing = max(0, lost - prior)
            let total = packets - before + missing
            if total > 0 { result.loss = Double(missing) * 100 / Double(total) }
        }
        return result
    }
}

struct VideoPerformance: Equatable {
    var idle = false, resumed = false, traffic = false, pathChanged = false
    var stalled = false
    var sampledAt: TimeInterval = 0
    var decodeMS: Double?
    var fps: Double?
    var rttMS: Double?
    var mbps: Double?
    var codec, mediaRoute: String?
    var p95Gap, maxGap: Double?
    var scheduledP95, scheduledMax: Double?
    var metal = false
    var jitterMS, delayMS, loss, displayedFPS: Double?
    var dropped, freezes, rendererDrops: Int?

    var decodeLabel: String {
        let number = decodeMS.map { String(format: "%.1f", $0) } ?? "—"
        return number + " ms"
    }
    var fpsLabel: String {
        let number = fps.map { String(format: "%.0f", $0) } ?? "—"
        return number + " FPS"
    }
    var latencyLabel: String {
        let number = rttMS.map { String(format: "%.0f", $0) } ?? "—"
        return number + " ms"
    }
    var bandwidthLabel: String {
        let number = mbps.map { String(format: $0 < 0.1 ? "%.2f" : "%.1f", $0) } ?? "—"
        return number + " Mbps"
    }
}

// Pressure needs motion plus a sustained presentation deficit. A quiet
// desktop or a single large delivery gap is not evidence of overload.
struct StreamQuality {
    private var streak = 0
    private var lastTime = 0.0

    mutating func change(_ samples: [VideoPerformance], reduced: Bool) -> Bool {
        if samples.count == 1, let time = samples.first?.sampledAt, time > 0 {
            guard time > lastTime else { return false }
            if time - lastTime > 3 { streak = 0 }
            lastTime = time
        }
        let active = samples.filter { !$0.idle && !$0.resumed && ($0.fps ?? 0) >= 24 && ($0.displayedFPS ?? 0) > 0 }
        let pressure = active.contains {
            ($0.displayedFPS ?? 0) < 0.86 * ($0.fps ?? 0) && ($0.p95Gap ?? 0) < 60
        }
        let steady = !active.isEmpty && active.allSatisfy {
            ($0.displayedFPS ?? 0) >= 0.97 * ($0.fps ?? 0) && ($0.loss ?? 0) < 1 && ($0.jitterMS ?? 0) < 20
        }
        streak = (reduced ? steady : pressure) ? streak + 1 : 0
        return streak >= (reduced ? 25 : 8)
    }
}
