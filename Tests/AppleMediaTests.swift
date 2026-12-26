// Compile only the Apple media manifest and public TailRoveCore. In particular,
// none of the Mac pasteboard, display settings or app type aliases are in scope.
import Foundation
import TailRoveCore

@MainActor private final class ClipboardProbe: ReceiverClipboard {
    var data = [Data]()
    var closes = 0
    func receive(_ packet: Data) { data.append(packet) }
    func receiverDidClose() { closes += 1 }
}

@main struct AppleMediaTests {
    @MainActor static func main() throws {
        let sink = ClipboardProbe()
        let channel = ClipboardChannel(sink)
        var ends = 0, changes = 0, updates = 0
        channel.onEnd = { _ in ends += 1 }
        channel.onCursor = { changes += 1 }
        channel.onUpdate = { updates += 1 }
        let cursor = Data([0x11, 4]) + Data("text".utf8)
        let payload = Data([0x15])
        let hint = Data([0x16]) + Data(count: 8)
        let locked = Data("session-locked".utf8)
        channel.receive(locked, binary: false)
        channel.receive(cursor, binary: true)
        channel.receive(cursor, binary: true)
        channel.receive(hint, binary: true)
        channel.receive(hint, binary: true)
        channel.receive(payload, binary: true)
        channel.invalidate()
        channel.receive(locked, binary: false)
        channel.receive(Data([0x11, 1, 65]), binary: true)
        channel.receive(payload, binary: true)
        precondition(changes == 1 && channel.cursor == "text" && updates == 1)
        precondition(ends == 1 && sink.data == [payload])

        let linked = try Receiver(clipboard: sink, linked: true)
        linked.close()
        precondition(sink.closes == 0)
        let primary = try Receiver(clipboard: sink)
        primary.close()
        primary.close()
        precondition(sink.closes == 1)

        let display = try JSONDecoder().decode(RemoteHost.Display.self, from: Data(#"{"id":"1","hdr":true}"#.utf8))
        let policy = StreamPolicy(display: display, hevc: true, allowHDR: true, automatic: true, headroom: 2)
        let offer = policy.offer("sdp", display: display.id, client: "test", limit: nil)
        precondition(offer.codec == "auto" && offer.hdr == true && offer.preferredCodec == "H265")
        let prior = VideoSample(stream: "a", timestamp: 1, frames: 0, decodeSeconds: 0)
        let latest = VideoSample(stream: "a", timestamp: 2, frames: 60, decodeSeconds: 0.12)
        let stats = latest.performance(since: prior)
        precondition(stats.fps == 60 && stats.decodeMS == 2)
        var recovery = PictureRecovery()
        let now = ContinuousClock.now
        precondition(recovery.request(at: now))
        precondition(!recovery.request(at: now + .seconds(1)))
        precondition(recovery.request(at: now + .seconds(2)))
        print("Standalone Apple media, clipboard lifecycle, stream policy, metrics and picture recovery passed")
    }
}
