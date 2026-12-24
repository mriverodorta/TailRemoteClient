import Foundation

// WebRTC handles packet jitter. Use a bounded presentation timeline for
// residual variation in the times at which its decoder delivers frames.
struct FramePacing {
    private var lastSource: Double?
    private var lastDue: Double?
    private var previousMode: PlaybackMode?
    private var drainingUntil: Double?

    mutating func schedule(source: Double, now: Double, mode: PlaybackMode, jitter: Double) -> Double {
        let target: Double
        switch mode {
        case .interactive: target = 0
        case .balanced: target = min(0.020, max(0, jitter - 0.005))
        case .smooth: target = min(0.100, max(0.033, jitter * 2.5))
        }
        var due = now + target
        // Grow a longer buffer gradually even across a mode boundary.
        // A discontinuity starts a new timeline instead of stretching old video.
        if let lastSource, let lastDue, source > lastSource,
           previousMode == mode || due > lastDue + (source - lastSource),
           source - lastSource < 0.2, lastDue > now - 0.2, target > 0 {
            let ideal = lastDue + (source - lastSource)
            let adjustment = min(0.001, max(-0.001, due - ideal))
            due = max(now, min(now + (mode == .smooth ? 0.115 : 0.030), ideal + adjustment))
        }
        // Only drain when switching to a shorter buffer. Do not accumulate
        // presentation delay from bursty network delivery in Interactive.
        if previousMode != mode {
            let interval = min(0.05, max(0, source - (lastSource ?? source)))
            drainingUntil = (lastDue ?? now) + interval * 0.8 > due ? now + 0.6 : nil
        }
        if let deadline = drainingUntil, now < deadline, let lastDue, let lastSource {
            let interval = source - lastSource
            let gap = interval > 0 && interval <= 0.05 ? interval * 0.8 : 0.001
            if lastDue + gap > due {
                due = min(now + 0.115, lastDue + gap)
            } else { drainingUntil = nil }
        } else {
            drainingUntil = nil
        }
        if let lastDue, lastDue > now, lastDue < now + 0.12 {
            due = max(lastDue + 0.0001, due)
        }
        previousMode = mode
        lastSource = source
        lastDue = due
        return due
    }
}

final class RenderMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var pacing = FramePacing()
    private var mode = PlaybackMode.interactive
    private var jitter = 0.0
    private var skips = 0
    private var delay = 0.0
    var snapshot: (skips: Int, delay: Double) { lock.withLock { (skips, delay) } }
    func configure(mode: PlaybackMode, jitter: Double) {
        lock.withLock { self.mode = mode; self.jitter = jitter }
    }
    func skip() { lock.withLock { skips += 1 } }
    func schedule(source: Double, now: Double) -> Double {
        lock.withLock {
            let due = pacing.schedule(source: source, now: now, mode: mode, jitter: jitter)
            delay = due - now
            return due
        }
    }
}
