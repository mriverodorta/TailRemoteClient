import Foundation

// Compare elapsed receiver time with elapsed RTP time. Neither clock needs
// to be synchronized with the other. A late batch consumes the reserve;
// its following closely spaced frames rebuild it at the source cadence.
struct FramePacing {
    // Keep the presentation queue shorter than the display-switch input barrier.
    static let maxDelay = 0.115
    private var lastSource: Double?
    private var lastArrival: Double?
    private var lastDue: Double?
    private var previousMode: PlaybackMode?
    private var drainingUntil: Double?
    private var lateness = 0.0
    private var peak = 0.0
    private var tick = 1.0 / 60
    mutating func rate(_ fps: Int) { tick = 1 / Double(max(30, fps)) }
    private var cadence = 1.0 / 60
    private var holdUntil = 0.0
    private var pressureUntil = 0.0

    mutating func rendererFull() {
        // At 60 FPS the longest Smooth delay can fill the system renderer.
        // Reserve space for the next burst, then probe for recovery.
        if let lastArrival { pressureUntil = lastArrival + 5 }
    }

    mutating func schedule(source: Double, now: Double, mode: PlaybackMode, jitter: Double) -> Double {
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

final class RenderMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var pacing = FramePacing()
    private var mode = PlaybackMode.interactive
    private var jitter = 0.0
    private var synchronizedAudio = false
    private var skips = 0
    private var delay = 0.0
    private var scheduled = FrameIntervals()
    func takeIntervals() -> (Double, Double)? { lock.withLock { scheduled.take() } }
    var snapshot: (skips: Int, delay: Double) { lock.withLock { (skips, delay) } }
    func configure(mode: PlaybackMode, jitter: Double) {
        lock.withLock { self.mode = mode; self.jitter = jitter }
    }
    func setRate(_ fps: Int) { lock.withLock { pacing.rate(fps) } }
    func setSynchronizedAudio(_ value: Bool) {
        lock.withLock { synchronizedAudio = value }
    }
    func skip() {
        lock.withLock {
            skips += 1
            pacing.rendererFull()
        }
    }
    func schedule(source: Double, now: Double) -> Double {
        lock.withLock {
            // WebRTC schedules synchronized playout against the audio clock.
            // Drain the extra video-only queue smoothly when audio starts.
            let due = pacing.schedule(source: source, now: now,
                                      mode: synchronizedAudio ? .interactive : mode, jitter: jitter)
            scheduled.record(due)
            delay = due - now
            return due
        }
    }
}
