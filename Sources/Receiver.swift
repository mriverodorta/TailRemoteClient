import CoreGraphics
import Foundation
import WebRTC
import VideoToolbox

// The default WebRTC profiles target small video calls. Apple Silicon can
// receive desktop-size H.264 through VideoToolbox at level 5.2.
private final class MacDecoder: NSObject, RTCVideoDecoderFactory {
    private let decoder = RTCDefaultVideoDecoderFactory()
    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        decoder.createDecoder(info)
    }
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        let standard = decoder.supportedCodecs()
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else { return standard }
        let profiles = ["640034", "42e034"].map { profile in
            RTCVideoCodecInfo(name: "H264", parameters: [
                "packetization-mode": "1", "level-asymmetry-allowed": "1", "profile-level-id": profile
            ])
        }
        return profiles + standard.filter { $0.name.uppercased() != "H264" }
    }
}

// libwebrtc calls renderers on its decoder thread. Publish dimensions only after
// the decoder supplies an actual frame, independent of connection state.
final class FrameMeter: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var dimensions = CGSize.zero
    private var frames = 0
    var snapshot: (size: CGSize, count: Int) { lock.withLock { (dimensions, frames) } }

    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock {
            dimensions = CGSize(width: Int(frame.width), height: Int(frame.height))
            frames += 1
        }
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
        return result
    }
}

struct VideoPerformance: Equatable {
    var decodeMS: Double?
    var fps: Double?
    var rttMS: Double?
    var mbps: Double?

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

@MainActor final class Receiver {
    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        RTCSetMinDebugLogLevel(.error)
        let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                               decoderFactory: MacDecoder())
        let options = RTCPeerConnectionFactoryOptions()
        options.ignoreVPNNetworkAdapter = false
        options.ignoreLoopbackNetworkAdapter = false
        factory.setOptions(options)
        return factory
    }()
    static let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    static func makePeer(delegate: RTCPeerConnectionDelegate? = nil) throws -> RTCPeerConnection {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.iceServers = []
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: delegate)
        else { throw ViewerError("Cannot initialize WebRTC.") }
        return peer
    }

    let peer: RTCPeerConnection
    let track: RTCVideoTrack
    private var audio: RTCRtpTransceiver?
    private(set) var receivingAudio = false
    let meter = FrameMeter()
    let clipboard: ClipboardSync?
    private let input: RTCDataChannel
    private let mouse: RTCDataChannel?
    private var closed = false
    var ready: Bool { input.readyState == .open && meter.snapshot.count > 0 }

    init(clipboard: ClipboardSync? = nil) throws {
        let pc = try Self.makePeer()
        let direction = RTCRtpTransceiverInit()
        direction.direction = .recvOnly
        guard let video = pc.addTransceiver(of: .video, init: direction),
              let remote = video.receiver.track as? RTCVideoTrack,
              let reliable = pc.dataChannel(forLabel: "input", configuration: RTCDataChannelConfiguration())
        else { throw ViewerError("Cannot create the video or input channel.") }
        let codecs = Self.factory.rtpReceiverCapabilities(forKind: "video").codecs
        let selected = codecs.filter { ["h264","rtx"].contains($0.name.lowercased()) }
        guard selected.contains(where: { $0.name.uppercased() == "H264" }) else {
            throw ViewerError("H.264 decoding is unavailable on this Mac.")
        }
        try video.setCodecPreferences(selected, error: ())
        let motion = RTCDataChannelConfiguration()
        motion.isOrdered = false
        motion.maxRetransmits = 0
        mouse = pc.dataChannel(forLabel: "mouse", configuration: motion)
        input = reliable
        self.clipboard = clipboard
        reliable.delegate = clipboard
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
        return try await Self.localSDP(description, on: peer)
    }

    func accept(_ sdp: String) async throws {
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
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
        guard let audio, let track = audio.receiver.track as? RTCAudioTrack else {
            throw ViewerError("WebRTC audio is unavailable.")
        }
        track.isEnabled = false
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
            let reply = try await exchange(sdp)
            guard !closed else { throw CancellationError() }
            try await accept(reply)
            var direction = RTCRtpTransceiverDirection.inactive
            guard audio.currentDirection(&direction), direction == desired else {
                throw ViewerError(enabled ? "The remote Mac did not accept audio." :
                    "The server did not stop sending audio.")
            }
            receivingAudio = enabled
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
            return VideoSample(stream: id, timestamp: stat.timestamp_us / 1_000_000,
                               frames: frames.intValue,
                               decodeSeconds: (stat.values["totalDecodeTime"] as? NSNumber)?.doubleValue,
                               path: path,
                               roundTripSeconds: (pair?.values["currentRoundTripTime"] as? NSNumber)?.doubleValue,
                               receivedBytes: (pair?.values["bytesReceived"] as? NSNumber)?.uint64Value,
                               sentBytes: (pair?.values["bytesSent"] as? NSNumber)?.uint64Value)
        }
        return nil
    }

    struct AudioStats {
        var packets = 0
        var duration = 0.0
        var energy = 0.0
    }

    func audioStats() async -> AudioStats {
        guard let audio, !closed else { return AudioStats() }
        let report = await peer.statistics(for: audio.receiver)
        var totals = AudioStats()
        for stat in report.statistics.values where stat.type == "inbound-rtp" {
            totals.packets += (stat.values["packetsReceived"] as? NSNumber)?.intValue ?? 0
            totals.duration += (stat.values["totalSamplesDuration"] as? NSNumber)?.doubleValue ?? 0
            totals.energy += (stat.values["totalAudioEnergy"] as? NSNumber)?.doubleValue ?? 0
        }
        return totals
    }

    @discardableResult func send(_ data: Data, motion: Bool = false) -> Bool {
        guard !closed, input.readyState == .open else { return false }
        let channel = motion && mouse?.readyState == .open ? (mouse ?? input) : input
        if motion && channel.bufferedAmount > 4096 { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    func close() {
        guard !closed else { return }
        playAudio(false)
        receivingAudio = false
        closed = true
        input.delegate = nil
        clipboard?.cancelCopy()
        track.remove(meter)
        mouse?.close()
        input.close()
        peer.close()
    }
}
