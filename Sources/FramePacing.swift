import TailRoveCore
import Foundation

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
