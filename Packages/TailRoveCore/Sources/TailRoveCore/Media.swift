import Foundation

// WebRTC assembles H.265 RTP packets into Annex B access units. VideoToolbox
// takes length-prefixed NAL units and a separate VPS/SPS/PPS configuration.
public struct HEVCAccessUnit: Sendable {
    public var configuration = [Int: Data]()
    public var picture = Data()
    public var randomAccess = false

    public init?(_ bytes: Data) {
        guard bytes.count >= 5, bytes.count <= 32 * 1024 * 1024 else { return nil }
        let valid = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let src = raw.bindMemory(to: UInt8.self)
            guard let base = src.baseAddress else { return false }
            var start: Int?
            var zeros = 0
            var slices = 0
            func append(_ from: Int, _ end: Int) -> Bool {
                guard end - from >= 2, src[from] & 0x80 == 0, src[from + 1] & 7 != 0 else { return false }
                let type = Int(src[from] >> 1) & 63
                if (32...34).contains(type) {
                    guard end - from < 65536 else { return false }
                    configuration[type] = Data(bytes: base + from, count: end - from)
                } else if type < 32 {
                    guard slices < 4096 else { return false }
                    slices += 1
                    if slices == 1 { picture.reserveCapacity(bytes.count) }
                    if (16...23).contains(type) { randomAccess = true }
                    var length = UInt32(end - from).bigEndian
                    withUnsafeBytes(of: &length) { picture.append(contentsOf: $0) }
                    picture.append(base + from, count: end - from)
                }
                return true
            }
            var i = 0
            while i < src.count {
                if src[i] == 0 { zeros += 1; i += 1; continue }
                if src[i] == 1 && zeros >= 2 {
                    if let start, !append(start, i - zeros) { return false }
                    start = i + 1
                } else if start == nil { return false }
                zeros = 0
                i += 1
                // Skip payload runs. Only zero bytes can start another Annex B prefix.
                if i < src.count, let next = memchr(base + i, 0, src.count - i) {
                    i = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(next))
                } else { break }
            }
            guard let start else { return false }
            return append(start, src.count - zeros)
        }
        guard valid else { return nil }
    }
}

public enum PlaybackMode: String, CaseIterable, Codable, Sendable {
    case interactive = "Interactive", balanced = "Balanced", smooth = "Smooth"
}

// Compare elapsed receiver time with elapsed RTP time. Neither clock needs
// to be synchronized with the other. A late batch consumes the reserve;
// its following closely spaced frames rebuild it at the source cadence.
public struct FramePacing: Sendable {
    public init() {}
    // Keep the presentation queue shorter than the display-switch input barrier.
    public static let maxDelay = 0.115
    private var lastSource: Double?
    private var lastArrival: Double?
    private var lastDue: Double?
    private var previousMode: PlaybackMode?
    private var drainingUntil: Double?
    private var lateness = 0.0
    private var peak = 0.0
    private var tick = 1.0 / 60
    public mutating func rate(_ fps: Int) { tick = 1 / Double(max(30, fps)) }
    private var cadence = 1.0 / 60
    private var holdUntil = 0.0
    private var pressureUntil = 0.0

    public mutating func rendererFull() {
        // At 60 FPS the longest Smooth delay can fill the system renderer.
        // Reserve space for the next burst, then probe for recovery.
        if let lastArrival { pressureUntil = lastArrival + 5 }
    }

    public mutating func schedule(source: Double, now: Double, mode: PlaybackMode, jitter: Double) -> Double {
        let interval = source - (lastSource ?? source)
        let elapsed = now - (lastArrival ?? now)
        let continuous = interval > 0 && interval < 0.2 && elapsed >= 0 && elapsed < 0.25
        if continuous {
            // Average source time independently for each display. The source
            // can vary between 60 and 30 FPS as capture conditions change.
            cadence += (min(interval, 0.1) - cadence) / 16
            // Let the transit baseline follow sustained changes in path delay.
            lateness = min(0.25, max(0, lateness + elapsed - interval * 1.01))
            if lateness >= peak {
                peak = lateness
                holdUntil = now + 0.85
            } else if now > holdUntil {
                peak = max(lateness, peak - elapsed * 0.025)
            }
        } else {
            // Idle desktop, timestamp reset or a new stream.
            pressureUntil = 0
            cadence = tick
            lateness = 0
            peak = 0
            drainingUntil = nil
        }

        let limit: Double
        let reserve: Double
        switch mode {
        case .interactive:
            limit = 0
            reserve = 0
        case .balanced:
            limit = 0.050
            reserve = max(min(0.020, jitter - 0.005), peak - 0.003)
        case .smooth:
            limit = now < pressureUntil ? min(Self.maxDelay, 5 * tick) : Self.maxDelay
            reserve = max(min(0.100, max(0.033, jitter * 2.5)), peak + 0.006)
        }
        let target = max(0, min(limit, reserve) - lateness)
        var due = now + target
        if continuous, let lastDue, let lastArrival {
            if limit > 0, peak > limit, mode == previousMode, drainingUntil == nil {
                // A pause longer than the buffer can leave several frames
                // arriving together, with very uneven source intervals. Spend
                // at most half the remaining reserve on each, allowing one
                // frame period wherever the latency budget permits it.
                let remaining = limit - (lastDue - lastArrival)
                let spacing = max(tick, min(cadence, 2 * tick, elapsed + remaining / 2))
                due = max(now, min(now + limit, lastDue + spacing))
            } else if limit > 0 {
                let ideal = lastDue + interval
                // Change speed gradually, even if a burst or a mode switch
                // changes the desired delay by many frame periods.
                let step = min(0.001, interval * 0.10)
                let adjustment = min(step, max(-step, due - ideal))
                due = max(now, min(now + limit, ideal + adjustment))
            }
            if previousMode != mode {
                drainingUntil = lastDue + interval * 0.8 > due ? now + 0.6 : nil
            }
            if let deadline = drainingUntil, now < deadline, lastDue + interval * 0.8 > due {
                due = min(now + Self.maxDelay, lastDue + min(0.040, interval * 0.8))
            } else {
                drainingUntil = nil
            }
        }
        if let lastDue, lastDue > now, lastDue <= now + Self.maxDelay {
            due = min(now + Self.maxDelay, max(lastDue + 0.0001, due))
        }
        previousMode = mode
        lastSource = source
        lastArrival = now
        lastDue = due
        return due
    }
}

public struct FrameIntervals: Sendable {
    public init() {}
    private var previous: Double?
    private var gaps = [Double]()
    private var maximum = 0.0
    public mutating func record(_ time: Double) {
        defer { previous = time }
        guard let previous, time > previous else { return }
        let gap = (time - previous) * 1000
        maximum = max(maximum, gap)
        if gaps.count < 240 { gaps.append(gap) }
    }
    public mutating func take() -> (Double, Double)? {
        guard !gaps.isEmpty else { return nil }
        gaps.sort()
        defer { gaps.removeAll(keepingCapacity: true); maximum = 0 }
        return (gaps[(95 * gaps.count - 1) / 100], maximum)
    }
}

// Sparse desktops can stop sending video. Require repeated independent
// failures before suspending input on a completely quiet video channel.
public struct StreamHealth: Sendable {
    public init() {}
    public private(set) var idle = false
    private var misses = 0
    private var encoded: Int?
    public mutating func check(_ host: Host?, session: String) -> Bool {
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
