import TailRoveCore
import CoreGraphics
import CoreVideo
import Foundation
import CoreImage
import WebRTC

enum StreamColor: String {
    case hdr10 = "HDR10"
    case p3 = "Display P3 · SDR"
    case sdr = "SDR"

    static func surface(_ buffer: RTCVideoFrameBuffer) -> CVPixelBuffer? {
        if let hdr = buffer as? HDRSurface { return hdr.image }
        guard let cv = buffer as? RTCCVPixelBuffer, !cv.requiresCropping() else { return nil }
        return cv.pixelBuffer
    }

    // An HDR-capable display can still send SDR, even during a Main10 session.
    static func detect(_ buffer: RTCVideoFrameBuffer) -> StreamColor {
        guard let image = surface(buffer) else { return .sdr }
        func matches(_ key: CFString, _ value: CFString) -> Bool {
            guard let tag = CVBufferCopyAttachment(image, key, nil) else { return false }
            return CFEqual(tag, value)
        }
        if HDRSurface.isTenBit(image),
           matches(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
           matches(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020) { return .hdr10 }
        return matches(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65) ? .p3 : .sdr
    }
}

// WebRTC's stock CVPixelBuffer wrapper only accepts 8-bit formats. Retain the
// VideoToolbox surface, including its PQ and BT.2020 tags, all the way to AVFoundation.
final class HDRSurface: NSObject, RTCVideoFrameBuffer {
    let image: CVPixelBuffer
    init(_ image: CVPixelBuffer) { self.image = image }
    var width: Int32 { Int32(CVPixelBufferGetWidth(image)) }
    var height: Int32 { Int32(CVPixelBufferGetHeight(image)) }
    static func isTenBit(_ image: CVPixelBuffer) -> Bool {
        let type = CVPixelBufferGetPixelFormatType(image)
        return type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
            type == kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange ||
            type == kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange ||
            type == kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange
    }

    // Only the legacy Metal fallback needs 8-bit planar pixels.
    private static let context = CIContext(options: [.cacheIntermediates: false])
    func toI420() -> RTCI420BufferProtocol {
        var dest: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, attrs, &dest) == kCVReturnSuccess,
              let dest else { return RTCI420Buffer(width: width, height: height) }
        let frame = CIImage(cvPixelBuffer: image, options: [.toneMapHDRtoSDR: true])
        Self.context.render(frame, to: dest, bounds: frame.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return RTCCVPixelBuffer(pixelBuffer: dest).toI420()
    }
}

// Use display capabilities rather than version thresholds. An older host must
// see the original offer, without HDR fields or a Main10 payload.
struct StreamPolicy: Equatable {
    let hevc: Bool
    let hdr: Bool
    let automatic: Bool

    init(display: RemoteHost.Display?, hevc: Bool, allowHDR: Bool, automatic: Bool, headroom: CGFloat) {
        self.hevc = hevc
        hdr = hevc && allowHDR && display?.hdr == true && headroom > 1
        self.automatic = hevc && automatic && display?.hdr != nil
    }

    func offer(_ sdp: String, display: String, client: String, limit: Int?) -> Offer {
        Offer(sdp: sdp, displayID: display, clientId: client,
              codec: automatic ? "auto" : hevc ? "H265" : "H264",
              preferredCodec: automatic ? "H265" : nil, hdr: hdr ? true : nil,
              hevcLevel: hevc ? 156 : nil, maxWidth: limit, maxHeight: limit)
    }
}
