import AppKit

enum VideoProfile: String, Codable, CaseIterable {
    case automatic = "Automatic", saver = "Data Saver", balanced = "Balanced"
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
    private var pressure = 0, clear = 0, level = 0
    private var baseline: Double?
    private var hiddenSamples = 0
    private(set) var reason: String?
    mutating func next(base: StreamTarget, sample: VideoPerformance, visible: Bool,
                       background: Bool, automatic: Bool, presenting: Bool = true) -> StreamTarget {
        if !visible {
            hiddenSamples = min(2, hiddenSamples + 1)
            if background && hiddenSamples >= 2 {
                return .init(fps: 30, maxBitrateMbps: min(3, base.maxBitrateMbps))
            }
        } else { hiddenSamples = 0 }
        if !automatic { return base }
        if visible && !sample.idle && !sample.resumed && (sample.fps ?? 0) >= 10 {
            if let rtt = sample.rttMS, rtt > 0 { baseline = min(baseline ?? rtt, rtt) }
            let jitter = sample.jitterMS ?? 0
            let congestion = (sample.loss ?? 0) >= 3 || jitter > 35 ||
                (sample.rttMS ?? 0) > max(120, (baseline ?? 50) * 3)
            let decode = (sample.decodeMS ?? 0) > 960 / Double(base.fps)
            let rendered = sample.displayedFPS ?? 0
            let rendering = presenting && rendered > 0 && rendered < (sample.fps ?? 0) * 0.85
            let constrained = congestion || decode || rendering
            pressure = constrained ? pressure + 1 : 0
            clear = !constrained && (sample.loss ?? 0) < 1 && jitter < 15 ? clear + 1 : 0
            if pressure >= 5 {
                level = min(3, level + 1)
                reason = congestion ? "Network congestion" : decode ? "Decoder load" : "Presentation load"
                pressure = 0
            }
            if clear >= 20 {
                level = max(0, level - 1)
                if level == 0 { reason = nil }
                clear = 0
            }
        } else { pressure = 0; clear = 0 }
        let index = StreamTarget.rates.firstIndex(of: base.fps) ?? 1
        return .init(fps: StreamTarget.rates[max(0, index - max(0, level - 1))],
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
