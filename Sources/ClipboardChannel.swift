import Foundation
import WebRTC

// Platform adapters decide which clipboard requests to accept and how to
// cancel outstanding work when the primary connection closes.
@MainActor protocol ReceiverClipboard: AnyObject {
    func receive(_ data: Data)
    func receiverDidClose()
}

// Each receiver owns its delegate. A queued reply from a closed receiver
// cannot complete a subsequent copy in another window.
@MainActor final class ClipboardChannel: NSObject, RTCDataChannelDelegate {
    private weak var sync: (any ReceiverClipboard)?
    var onEnd: ((String) -> Void)?
    var onCursor: (() -> Void)?
    var onUpdate: (() -> Void)?
    private var nextUpdate = ContinuousClock.now
    var cursor = "default" {
        didSet { if oldValue != cursor { onCursor?() } }
    }
    private var closed = false

    func invalidate() {
        closed = true
        sync = nil
        onEnd = nil
        onCursor = nil
        onUpdate = nil
    }

    func receive(_ data: Data, binary: Bool) {
        guard !closed else { return }
        if !binary {
            switch String(data: data, encoding: .utf8) {
            case "session-replaced": onEnd?("Another viewer took control.")
            case "direction-switched": onEnd?("The direction of control changed.")
            case "session-locked": onEnd?("The remote computer locked the session.")
            default: break
            }
        } else if data.first == 0x16 {
            // Use the event only as a hint. Fetch the authoritative, bounded status.
            if data.count >= 9, .now >= nextUpdate {
                nextUpdate = .now + .seconds(2)
                onUpdate?()
            }
        } else if data.first == 0x11, data.count > 2, Int(data[data.startIndex + 1]) == data.count - 2 {
            cursor = String(data: data.dropFirst(2), encoding: .utf8) ?? "default"
        } else { sync?.receive(data) }
    }
    init(_ sync: (any ReceiverClipboard)?) { self.sync = sync }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data, binary = buffer.isBinary
        guard !data.isEmpty, binary ? data.count <= 1_048_576 : data.count <= 64 else { return }
        Task { @MainActor [weak self] in self?.receive(data, binary: binary) }
    }
}
