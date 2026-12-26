import Foundation
import VideoToolbox
import WebRTC

// VideoToolbox may call its output handler on another thread. Transfer the
// retained image back to the serial decoder before invoking WebRTC.
private final class DecodedImage: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CVImageBuffer?
    func set(_ value: CVImageBuffer) { lock.withLock { image = value } }
    func take() -> CVImageBuffer? { lock.withLock { defer { image = nil }; return image } }
}

// WebRTC assembles H.265 RTP packets into Annex B access units. VideoToolbox
// takes length-prefixed NAL units and a separate VPS/SPS/PPS configuration.
struct HEVCAccessUnit {
    var configuration = [Int: Data]()
    var picture = Data()
    var randomAccess = false

    init?(_ bytes: Data) {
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

final class HEVCDecoder: NSObject, RTCVideoDecoder {
    static let available = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    private var callback: RTCVideoDecoderCallback?
    private var parameters = [Int: Data]()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?

    func implementationName() -> String { "VideoToolbox HEVC" }
    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { self.callback = callback }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int { Self.available ? 0 : -1 }
    func release() -> Int {
        reset()
        callback = nil
        parameters.removeAll()
        return 0
    }
    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }
    deinit { reset() }

    private func configure() -> Bool {
        guard let vps = parameters[32], let sps = parameters[33], let pps = parameters[34] else { return false }
        let sizes = [vps.count, sps.count, pps.count]
        var desc: CMFormatDescription?
        let result = vps.withUnsafeBytes { v in sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
            let ptrs = [v,s,p].compactMap { $0.bindMemory(to: UInt8.self).baseAddress }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil,
                parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
        }}}
        guard result == noErr, let desc else { return false }
        let size = desc.dimensions
        guard size.width > 0, size.height > 0, size.width <= 8192, size.height <= 8192,
              Int(size.width) * Int(size.height) <= 35_651_584 else { return false }
        let decoder = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                           kCVPixelBufferMetalCompatibilityKey: true]
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: desc, decoderSpecification: decoder,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session) == noErr, let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = desc
        return true
    }

    func decode(_ encoded: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo: RTCCodecSpecificInfo?,
                renderTimeMs: Int64) -> Int {
        guard let callback, let unit = HEVCAccessUnit(encoded.buffer) else { return -1 }
        for (id, value) in unit.configuration where parameters[id] != value {
            parameters[id] = value
            reset()
        }
        if unit.picture.isEmpty { return 0 }
        if missingFrames { reset() }
        if session == nil && (!unit.randomAccess || !configure()) { return -1 }
        guard let session, let format else { return -1 }
        let size = unit.picture.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size,
            flags: 0, blockBufferOut: &block) == noErr, let block,
            unit.picture.withUnsafeBytes({ raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                               offsetIntoDestination: 0, dataLength: size)
            }) == noErr else { return -1 }
        var sample: CMSampleBuffer?
        var length = size
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &length, sampleBufferOut: &sample) == noErr, let sample else { return -1 }
        let timestamp = encoded.timeStamp
        let rotation = encoded.rotation
        // With no asynchronous or temporal processing flag, VT calls the handler before return.
        let decoded = DecodedImage()
        let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                       infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { decoded.set(image) }
        }
        guard result == noErr, let image = decoded.take() else { reset(); return -1 }
        let pixels: RTCVideoFrameBuffer
        if HDRSurface.isTenBit(image) {
            pixels = HDRSurface(image)
        } else {
            pixels = RTCCVPixelBuffer(pixelBuffer: image)
        }
        let frame = RTCVideoFrame(buffer: pixels, rotation: rotation,
                                  timeStampNs: Int64(timestamp) * 1_000_000_000 / 90_000)
        frame.timeStamp = Int32(bitPattern: timestamp)
        callback(frame)
        return 0
    }
}
