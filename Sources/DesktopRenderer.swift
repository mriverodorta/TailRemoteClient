import AVFoundation
import WebRTC

// WebRTC already schedules decoded frames. Pass VideoToolbox surfaces straight
// to AVFoundation instead of converting each frame to I420 and uploading it.
final class DesktopRenderer: NSObject, RTCVideoRenderer {
    private let output: AVSampleBufferVideoRenderer
    private let meter: RenderMeter
    private var format: CMVideoFormatDescription?
    private var fallback: ((RTCVideoFrame) -> Void)?

    init(output: AVSampleBufferVideoRenderer, meter: RenderMeter = RenderMeter(), fallback: @escaping (RTCVideoFrame) -> Void) {
        self.output = output
        self.meter = meter
        self.fallback = fallback
    }

    func setSize(_ size: CGSize) {}

    // A single video track delivers frames serially, outside the main thread.
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let fallback else { return }
        guard frame.rotation == ._0, let buffer = frame.buffer as? RTCCVPixelBuffer,
              !buffer.requiresCropping(),
              frame.width == CVPixelBufferGetWidth(buffer.pixelBuffer),
              frame.height == CVPixelBufferGetHeight(buffer.pixelBuffer),
              output.status != .failed else {
            self.fallback = nil
            fallback(frame)
            return
        }
        // Don't queue stale frames if the display can't keep up.
        guard output.isReadyForMoreMediaData else { meter.skip(); return }
        let image = buffer.pixelBuffer
        do {
            let description: CMVideoFormatDescription
            if let format, format.matchesImageBuffer(image) {
                description = format
            } else {
                description = try CMVideoFormatDescription(imageBuffer: image)
                format = description
            }
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            let source = frame.timeStamp == 0 ? Double(frame.timeStampNs) / 1e9 :
                Double(UInt32(bitPattern: frame.timeStamp)) / 90_000
            let due = meter.schedule(source: source, now: now)
            let timing = CMSampleTimingInfo(duration: .invalid,
                presentationTimeStamp: CMTime(seconds: due, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: image, formatDescription: description, sampleTiming: timing)
            if due <= now { sample.sampleAttachments[0][.displayImmediately] = true }
            output.enqueue(sample)
        } catch {
            self.fallback = nil
            fallback(frame)
        }
    }
}
