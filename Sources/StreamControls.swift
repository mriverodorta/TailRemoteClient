import AppKit

// Only a definite rejection disables sizing. A lost response can mean that
// the host resized, so reassert even an unchanged limit on the next attempt.
struct SizeRetry {
    enum Result { case applied, delayed, unsupported }
    private var failures = 0
    private var retry: ContinuousClock.Instant?
    private var unsupported = false
    var uncertain: Bool { retry != nil }
    func ready(at now: ContinuousClock.Instant) -> Bool {
        !unsupported && (retry.map { now >= $0 } ?? true)
    }
    mutating func record(_ result: Result, at now: ContinuousClock.Instant) {
        switch result {
        case .applied: self = Self()
        case .unsupported: unsupported = true; retry = nil
        case .delayed:
            failures = min(failures + 1, 5)
            retry = now + .seconds(1 << failures)
        }
    }
}

enum VideoProfile: String, Codable, CaseIterable {
    case automatic = "Automatic", saver = "Data Saver", economy = "Low Data", balanced = "Balanced"
    case high = "High Quality", ultra = "Ultra", custom = "Custom"
}

struct StreamTarget: Equatable, Encodable {
    var fps: Int
    var maxBitrateMbps: Int
    let updateBitrate = true
    static let legacy = Self(fps: 60, maxBitrateMbps: 25)
    static let rates = [30, 60, 90, 120]
    var label: String { "\(fps) FPS · \(maxBitrateMbps) Mbps cap" }
}

extension ViewerOptions {
    func target(local: Int, remote: Double?, multiple: Bool) -> StreamTarget {
        switch videoProfile {
        case .economy: return .init(fps: 30, maxBitrateMbps: 3)
        case .saver: return .init(fps: 30, maxBitrateMbps: 5)
        case .balanced: return .init(fps: 60, maxBitrateMbps: 15)
        case .high: return .legacy
        case .ultra: return .init(fps: 120, maxBitrateMbps: 50)
        case .custom:
            return .init(fps: StreamTarget.rates.contains(customFPS) ? customFPS : 60,
                         maxBitrateMbps: min(50, max(1, bitrateCap)))
        case .automatic:
            guard let remote, remote.isFinite, remote > 0 else { return .legacy }
            let upper = min(Double(local > 0 ? local : 60), remote, multiple ? 60 : 120)
            let fps = StreamTarget.rates.last { Double($0) <= upper + 0.5 } ?? 30
            return .init(fps: fps, maxBitrateMbps: fps > 60 ? 40 : 25)
        }
    }

    func virtualRate(local: Int) -> Int {
        if [60,120].contains(virtualHz) { return virtualHz }
        return local > 60 ? 120 : 60
    }
}

// A cap complements the host's congestion controller. Avoid rapid oscillation
// on an isolated burst, an idle desktop or an interval without measurements.
struct StreamGovernor {
    private var pressure = 0, level = 0
    // Require 20 healthy samples in the last 24. Isolated latency spikes
    // can delay a step up, but sustained pressure always resets progress.
    private var clear: UInt32 = 0
    private var baseline: Double?
    private var decoderSteps = 0
    private var decoderClear = 0
    private var decoderPressure = 0
    private var hiddenSamples = 0
    private(set) var reason: String?
    mutating func next(base: StreamTarget, sample: VideoPerformance, visible: Bool,
                       background: Bool, automatic: Bool, presenting: Bool = true, appliedFPS: Int? = nil) -> StreamTarget {
        if !visible {
            hiddenSamples = min(2, hiddenSamples + 1)
            if background && hiddenSamples >= 2 {
                return .init(fps: 30, maxBitrateMbps: min(3, base.maxBitrateMbps))
            }
        } else { hiddenSamples = 0 }
        if !automatic { return base }
        if sample.pathChanged {
            baseline = nil
            pressure = 0
            clear = 0
            if reason == "Network congestion" { level = 0; reason = nil }
        }
        let index = StreamTarget.rates.firstIndex(of: base.fps) ?? 1
        func fps(_ steps: Int) -> Int { StreamTarget.rates[max(0, index - steps)] }
        let current = appliedFPS.flatMap { StreamTarget.rates.contains($0) ? $0 : nil } ??
            fps(max(decoderSteps, level - 1))
        if visible && !sample.idle && !sample.resumed && ((sample.fps ?? 0) >= 10 || sample.traffic) {
            if let rtt = sample.rttMS, rtt > 0 { baseline = min(baseline ?? rtt, rtt) }
            let congestion = (sample.loss ?? 0) >= 3 || (sample.jitterMS ?? 0) > 35 ||
                (sample.rttMS ?? 0) > max(120, (baseline ?? 50) * 3)
            let rendered = sample.displayedFPS ?? 0
            let rendering = presenting && rendered > 0 && rendered < (sample.fps ?? 0) * 0.85
            let decode = (sample.decodeMS ?? 0) > 960 / Double(current)
            let healthy = (sample.loss ?? 100) < 1 && (sample.jitterMS ?? 100) < 15 && !congestion
            decoderPressure = decode ? decoderPressure + 1 : 0
            decoderClear = !decode && healthy && !rendering && sample.decodeMS != nil ? decoderClear + 1 : 0
            if decoderPressure >= 5 {
                decoderSteps = min(index, decoderSteps + 1)
                decoderPressure = 0
            } else if decoderClear >= 30 {
                decoderSteps = max(0, decoderSteps - 1)
                decoderClear = 0
            }
            pressure = congestion || rendering ? pressure + 1 : 0
            let good = healthy && !rendering
            clear = ((clear << 1) | (good ? 1 : 0)) & 0xFF_FFFF
            if pressure >= 5 {
                level = min(3, level + 1)
                reason = congestion ? "Network congestion" : "Presentation load"
                pressure = 0
                clear = 0
            }
            if good && clear.nonzeroBitCount >= 20 {
                level = max(0, level - 1)
                clear = 0
            }
        } else { pressure = 0; clear = 0; decoderPressure = 0; decoderClear = 0 }
        if level == 0 { reason = decoderSteps > 0 ? "Decoder load" : nil }
        return .init(fps: fps(max(decoderSteps, level - 1)),
                     maxBitrateMbps: max(1, base.maxBitrateMbps * [100,75,50,30][level] / 100))
    }
}

struct EncoderStats: Decodable {
    var avgEncodeMs: Double?
    var framesPerSecond: Double?
    var hdr: Bool?
    var networkPath, encoderImplementation: String?
    var route: String? {
        if networkPath == "direct" { return "Direct" }
        if networkPath == "peer-relay" { return "Peer relay" }
        if networkPath?.hasPrefix("relay:") == true { return "DERP relay" }
        return nil
    }
}

struct PictureRecovery {
    var acknowledged = false
    private var lastRequest: ContinuousClock.Instant?
    mutating func request(at now: ContinuousClock.Instant) -> Bool {
        guard lastRequest.map({ now - $0 >= .seconds(2) }) ?? true else { return false }
        lastRequest = now
        return true
    }
}
