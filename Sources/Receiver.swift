import TailRoveCore
import CoreGraphics
import Foundation
import WebRTC
import VideoToolbox

// The default WebRTC profiles target small video calls. Apple Silicon can
// receive desktop-size H.264 through VideoToolbox at level 5.2.
private final class AppleVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let decoder = RTCDefaultVideoDecoderFactory()
    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        if info.name.uppercased() == "H265" { return HEVCDecoder() }
        return decoder.createDecoder(info)
    }
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        let standard = decoder.supportedCodecs()
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else { return standard }
        let profiles = ["640034", "42e034"].map { profile in
            RTCVideoCodecInfo(name: "H264", parameters: [
                "packetization-mode": "1", "level-asymmetry-allowed": "1", "profile-level-id": profile
            ])
        }
        let hevc = HEVCDecoder.available ? ["1", "2"].map { profile in
            RTCVideoCodecInfo(name: "H265", parameters: [
                "profile-id": profile, "tier-flag": "0", "level-id": "156", "tx-mode": "SRST"
            ])
        } : []
        return profiles + hevc + standard.filter { $0.name.uppercased() != "H264" }
    }
}

// libwebrtc calls renderers on its decoder thread. Publish dimensions only after
// the decoder supplies an actual frame, independent of connection state.
final class FrameMeter: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var dimensions = CGSize.zero
    private var frames = 0
    private var color: StreamColor?
    var streamColor: StreamColor? { lock.withLock { color } }
    private var intervals = FrameIntervals()
    func takeIntervals() -> (Double, Double)? { lock.withLock { intervals.take() } }
    var snapshot: (size: CGSize, count: Int) { lock.withLock { (dimensions, frames) } }

    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock {
            dimensions = CGSize(width: Int(frame.width), height: Int(frame.height))
            intervals.record(ProcessInfo.processInfo.systemUptime)
            frames += 1
            color = StreamColor.detect(frame.buffer)
        }
    }
}

struct WheelSample {
    let point: Point
    var dx, dy: Float
    let modifiers: UInt8
    let pixel: Bool
    let phase, momentum: UInt

    var packet: Data { Wire.wheel(point, dx: dx, dy: dy, mods: modifiers, pixel: pixel) }
    mutating func merge(_ next: Self) -> Bool {
        guard pixel, next.pixel, modifiers == next.modifiers, point == next.point,
              phase == next.phase, momentum == next.momentum,
              dx * next.dx >= 0, dy * next.dy >= 0,
              abs(dx + next.dx) <= 120, abs(dy + next.dy) <= 120 else { return false }
        dx += next.dx
        dy += next.dy
        return true
    }
}

@MainActor final class Receiver {
    private static let initializeWebRTC: Void = {
        RTCInitializeSSL()
        RTCSetMinDebugLogLevel(.error)
    }()
    private static func makeFactory() -> RTCPeerConnectionFactory {
        _ = initializeWebRTC
        let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                               decoderFactory: AppleVideoDecoderFactory())
        let options = RTCPeerConnectionFactoryOptions()
        options.ignoreVPNNetworkAdapter = false
        options.ignoreLoopbackNetworkAdapter = false
        factory.setOptions(options)
        return factory
    }
    static let factory = makeFactory()
    // A second display can block the shared network thread during ICE
    // setup. Give linked peers their own worker and network queues.
    private let peerFactory: RTCPeerConnectionFactory
    static let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    static func makePeer(delegate: RTCPeerConnectionDelegate? = nil,
                         using instance: RTCPeerConnectionFactory? = nil) throws -> RTCPeerConnection {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.iceServers = []
        guard let peer = (instance ?? factory).peerConnection(with: config, constraints: constraints, delegate: delegate)
        else { throw ViewerError("Cannot initialize WebRTC.") }
        return peer
    }

    let peer: RTCPeerConnection
    let track: RTCVideoTrack
    private var audio: RTCRtpTransceiver?
    private(set) var receivingAudio = false
    private var sharedClock = false
    private(set) var synchronizedAudio = false

    // A shared MediaStream lets WebRTC synchronize the two tracks. Older
    // hosts put audio and video in independent streams. Ignore SSRC aliases.
    static func sharedMediaStream(_ sdp: String) -> Bool {
        var kind = ""
        var audio = Set<Substring>(), video = Set<Substring>()
        for line in sdp.split(whereSeparator: { $0.isNewline }) {
            if line.hasPrefix("m=") {
                let fields = line.dropFirst(2).split(separator: " ")
                kind = fields.count > 1 && fields[1] != "0" ? String(fields[0]) : ""
            } else if line.hasPrefix("a=msid:"),
                      let id = line.dropFirst(7).split(separator: " ").first, id != "-" {
                if kind == "audio" { audio.insert(id) }
                if kind == "video" { video.insert(id) }
            }
        }
        return !audio.isDisjoint(with: video)
    }
    var onUpdate: (() -> Void)? {
        get { clipboardChannel.onUpdate }
        set { clipboardChannel.onUpdate = newValue }
    }
    var onCursor: (() -> Void)? {
        get { clipboardChannel.onCursor }
        set { clipboardChannel.onCursor = newValue }
    }
    var cursorShape: String { clipboardChannel.cursor }
    var onEnd: ((String) -> Void)? {
        get { clipboardChannel.onEnd }
        set { clipboardChannel.onEnd = newValue }
    }
    private var picture = PictureRecovery()
    private func sendControl(_ text: String) -> Bool {
        !closed && controlsReady && input.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }
    func acknowledgeVideo() {
        if !picture.acknowledged, meter.snapshot.count > 0 { picture.acknowledged = sendControl("video-ready") }
    }
    func requestPicture() {
        if controlsReady, picture.request(at: .now) { _ = sendControl("request-keyframe") }
    }
    let meter = FrameMeter()
    let renderMeter = RenderMeter()
    let clipboardSink: (any ReceiverClipboard)?
    private let clipboardChannel: ClipboardChannel
    let linked: Bool
    private let input: RTCDataChannel
    private let mouse: RTCDataChannel?
    private var closed = false
    private let restrictMedia: Bool
    var controlsReady: Bool { input.readyState == .open }
    var ready: Bool { controlsReady && meter.snapshot.count > 0 }

    init(clipboard: (any ReceiverClipboard)? = nil, hevc: Bool = false, hdr: Bool = false, restrictMedia: Bool = false, linked: Bool = false) throws {
        self.restrictMedia = restrictMedia
        peerFactory = linked ? Self.makeFactory() : Self.factory
        let pc = try Self.makePeer(using: peerFactory)
        let direction = RTCRtpTransceiverInit()
        direction.direction = .recvOnly
        guard let video = pc.addTransceiver(of: .video, init: direction),
              let remote = video.receiver.track as? RTCVideoTrack,
              let reliable = pc.dataChannel(forLabel: "input", configuration: RTCDataChannelConfiguration())
        else { throw ViewerError("Cannot create the video or input channel.") }
        let codecs = peerFactory.rtpReceiverCapabilities(forKind: "video").codecs
        let hevcCodecs = codecs.filter {
            $0.name.uppercased() == "H265" && (hdr || $0.parameters["profile-id"] != "2")
        }
        let selected = (hevc ? hevcCodecs : []) + codecs.filter { ["h264","rtx"].contains($0.name.lowercased()) }
        guard selected.contains(where: { $0.name.uppercased() == "H264" }) else {
            #if os(macOS)
            throw ViewerError("H.264 decoding is unavailable on this Mac.")
            #else
            throw ViewerError("H.264 decoding is unavailable on this device.")
            #endif
        }
        try video.setCodecPreferences(selected, error: ())
        let motion = RTCDataChannelConfiguration()
        motion.isOrdered = false
        motion.maxRetransmits = 0
        mouse = pc.dataChannel(forLabel: "mouse", configuration: motion)
        input = reliable
        self.clipboardSink = clipboard
        self.linked = linked
        clipboardChannel = ClipboardChannel(clipboard)
        reliable.delegate = clipboardChannel
        peer = pc
        track = remote
        track.add(meter)
    }

    static func localSDP(_ description: RTCSessionDescription, on pc: RTCPeerConnection) async throws -> String {
        try await pc.setLocalDescription(description)
        for _ in 0..<60 where pc.iceGatheringState != .complete {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let sdp = pc.localDescription?.sdp else { throw ViewerError("Missing local connection details.") }
        return sdp
    }

    func offer() async throws -> String {
        let description = try await peer.offer(for: Self.constraints)
        let sdp = try await Self.localSDP(description, on: peer)
        return restrictMedia ? try MediaPath.tailOnly(sdp) : sdp
    }

    func accept(_ sdp: String) async throws {
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: restrictMedia ? try MediaPath.tailOnly(sdp) : sdp))
    }

    // Match the TailRemote viewer's stereo Opus negotiation. Do not add a
    // microphone track or change the original video and data channels.
    static func stereoOffer(_ sdp: String) -> String {
        let eol = sdp.contains("\r\n") ? "\r\n" : "\n"
        var lines = sdp.components(separatedBy: eol)
        guard let index = lines.firstIndex(where: { $0.hasPrefix("m=audio ") }) else { return sdp }
        let end = lines[(index + 1)...].firstIndex(where: { $0.hasPrefix("m=") }) ?? lines.endIndex
        let section = lines[index..<end]
        guard let mapping = section.firstIndex(where: {
            $0.hasPrefix("a=rtpmap:") && $0.lowercased().hasSuffix(" opus/48000/2")
        }) else { return sdp }
        let payload = lines[mapping].dropFirst("a=rtpmap:".count).prefix { $0 != " " }
        let prefix = "a=fmtp:\(payload) "
        let stereo = ["stereo=1", "sprop-stereo=1"]
        if let fmtp = section.firstIndex(where: { $0.hasPrefix(prefix) }) {
            var params = lines[fmtp].dropFirst(prefix.count).split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("stereo=") && !$0.hasPrefix("sprop-stereo=") }
            params += stereo
            lines[fmtp] = prefix + params.joined(separator: ";")
        } else {
            lines.insert(prefix + stereo.joined(separator: ";"), at: mapping + 1)
        }
        return lines.joined(separator: eol)
    }

    func negotiateAudio(_ enabled: Bool, exchange: (String) async throws -> String) async throws {
        guard !closed else { throw CancellationError() }
        let desired: RTCRtpTransceiverDirection = enabled ? .recvOnly : .inactive
        if audio?.isStopped != false {
            guard enabled else { return }
            let direction = RTCRtpTransceiverInit()
            direction.direction = desired
            audio = peer.addTransceiver(of: .audio, init: direction)
        }
        guard let audio, audio.receiver.track is RTCAudioTrack else {
            throw ViewerError("WebRTC audio is unavailable.")
        }
        playAudio(false)
        do {
            // Disabling the local track alone leaves the sender running. Keep
            // this media section reusable and negotiate its direction instead.
            var error: NSError?
            audio.setDirection(desired, error: &error)
            if let error { throw error }
            let proposal = try await peer.offer(for: Self.constraints)
            let offer = RTCSessionDescription(type: .offer, sdp: Self.stereoOffer(proposal.sdp))
            let sdp = try await Self.localSDP(offer, on: peer)
            guard !closed else { throw CancellationError() }
            let reply = try await exchange(restrictMedia ? MediaPath.tailOnly(sdp) : sdp)
            guard !closed else { throw CancellationError() }
            try await accept(reply)
            guard !closed else { throw CancellationError() }
            var direction = RTCRtpTransceiverDirection.inactive
            guard audio.currentDirection(&direction), direction == desired else {
                throw ViewerError(enabled ? "The remote Mac did not accept audio." :
                    "The server did not stop sending audio.")
            }
            receivingAudio = enabled
            sharedClock = enabled && Self.sharedMediaStream(reply)
        } catch {
            if !closed && peer.signalingState == .haveLocalOffer {
                try? await peer.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""))
            }
            throw error
        }
    }

    func playAudio(_ enabled: Bool) {
        // Use the native WebRTC track at unity gain. Core Audio controls the
        // output level, so a previous app slider cannot attenuate the signal.
        guard let track = audio?.receiver.track as? RTCAudioTrack else { return }
        track.isEnabled = receivingAudio && enabled
        synchronizedAudio = track.isEnabled && sharedClock
        renderMeter.setSynchronizedAudio(synchronizedAudio)
    }

    func videoSample() async -> VideoSample? {
        guard !closed else { return nil }
        // One report for the single video stream and its actual media route.
        // An ICE nomination alone doesn't identify the selected pair.
        let stats = await peer.statistics().statistics
        for (id, stat) in stats where stat.type == "inbound-rtp" {
            guard let frames = stat.values["framesDecoded"] as? NSNumber else { continue }
            let transport = (stat.values["transportId"] as? String).flatMap { stats[$0] }
            let path = transport?.values["selectedCandidatePairId"] as? String
            let pair = path.flatMap { stats[$0] }
            let codec = (stat.values["codecId"] as? String).flatMap { stats[$0]?.values["mimeType"] as? String }
            let remote = (pair?.values["remoteCandidateId"] as? String).flatMap { stats[$0] }
            let address = (remote?.values["address"] ?? remote?.values["ip"]) as? String
            let media = address.flatMap { MediaPath.classify($0) }
            let render = renderMeter.snapshot
            let gaps = meter.takeIntervals()
            let scheduled = renderMeter.takeIntervals()
            return VideoSample(stream: id, timestamp: stat.timestamp_us / 1_000_000,
                               frames: frames.intValue,
                               decodeSeconds: (stat.values["totalDecodeTime"] as? NSNumber)?.doubleValue,
                               path: path,
                               roundTripSeconds: (pair?.values["currentRoundTripTime"] as? NSNumber)?.doubleValue,
                               receivedBytes: (pair?.values["bytesReceived"] as? NSNumber)?.uint64Value,
                               sentBytes: (pair?.values["bytesSent"] as? NSNumber)?.uint64Value,
                               codec: codec?.components(separatedBy: "/").last, mediaRoute: media,
                               jitter: (stat.values["jitter"] as? NSNumber)?.doubleValue,
                               packets: (stat.values["packetsReceived"] as? NSNumber)?.intValue,
                               lost: (stat.values["packetsLost"] as? NSNumber)?.intValue,
                               dropped: (stat.values["framesDropped"] as? NSNumber)?.intValue,
                               freezes: (stat.values["freezeCount"] as? NSNumber)?.intValue,
                               rendererDrops: render.skips, queuedDelay: render.delay,
                               p95Gap: gaps?.0, maxGap: gaps?.1,
                               scheduledP95: scheduled?.0, scheduledMax: scheduled?.1)
        }
        return nil
    }

    struct AudioStats {
        var streams = [String: Int]()
        var packets: Int { streams.values.reduce(0, +) }
        enum Change { case unknown, quiet, advancing }
        func change(since old: Self) -> Change {
            guard !streams.isEmpty, streams.keys == old.streams.keys,
                  streams.allSatisfy({ $0.value >= (old.streams[$0.key] ?? 0) }) else { return .unknown }
            return streams == old.streams ? .quiet : .advancing
        }
        var duration = 0.0
        var energy = 0.0
    }

    func audioStats() async -> AudioStats {
        guard let audio, !closed else { return AudioStats() }
        let report = await peer.statistics(for: audio.receiver)
        var totals = AudioStats()
        for stat in report.statistics.values where stat.type == "inbound-rtp" {
            guard let packets = stat.values["packetsReceived"] as? NSNumber else { return AudioStats() }
            let source = (stat.values["ssrc"] as? NSNumber)?.stringValue ?? ""
            totals.streams[stat.id + "/" + source] = packets.intValue
            totals.duration += (stat.values["totalSamplesDuration"] as? NSNumber)?.doubleValue ?? 0
            totals.energy += (stat.values["totalAudioEnergy"] as? NSNumber)?.doubleValue ?? 0
        }
        return totals
    }

    private var motionRetry: Task<Void,Never>?
    private var latestMotion: Data?
    private var wheelFlush: Task<Void,Never>?
    private var wheel: WheelSample?
    private var lastWheel: ContinuousClock.Instant?

    func scroll(_ sample: WheelSample, continuous: Bool) {
        discardMotion()
        if continuous, wheel?.merge(sample) == true { return }
        flushWheel()
        let now = ContinuousClock.now
        if continuous, let lastWheel, now - lastWheel < .milliseconds(4) {
            wheel = sample
            wheelFlush = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(4))
                if !Task.isCancelled { self?.flushWheel() }
            }
        } else {
            _ = transmit(sample.packet, motion: false)
            lastWheel = continuous ? now : nil
        }
    }

    private func flushWheel() {
        guard let wheel else { return }
        wheelFlush?.cancel()
        wheelFlush = nil
        self.wheel = nil
        lastWheel = .now
        _ = transmit(wheel.packet, motion: false)
    }
    private func discardMotion() {
        motionRetry?.cancel()
        motionRetry = nil
        latestMotion = nil
    }
    func finishInput() {
        discardMotion()
        flushWheel()
        lastWheel = nil
    }

    @discardableResult func send(_ data: Data, motion: Bool = false) -> Bool {
        if !motion { finishInput() }
        else { flushWheel() }
        guard !closed, input.readyState == .open else { return false }
        if motion, motionRetry != nil { latestMotion = data; return true }
        if transmit(data, motion: motion) { return true }
        guard motion else { return false }
        // The free pointer can skip intermediate positions. Never replay it after a button or key.
        latestMotion = data
        motionRetry = Task { [weak self] in
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(8))
                guard !Task.isCancelled, let self, let data = self.latestMotion else { return }
                if self.transmit(data, motion: true) { break }
            }
            self?.discardMotion()
        }
        return true
    }

    private func transmit(_ data: Data, motion: Bool) -> Bool {
        guard !closed, input.readyState == .open else { return false }
        let channel = motion && mouse?.readyState == .open ? (mouse ?? input) : input
        if motion && channel.bufferedAmount > 4096 { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    func close() {
        guard !closed else { return }
        finishInput()
        playAudio(false)
        receivingAudio = false
        closed = true
        input.delegate = nil
        clipboardChannel.invalidate()
        if !linked { clipboardSink?.receiverDidClose() }
        track.remove(meter)
        mouse?.close()
        input.close()
        peer.close()
    }
}
