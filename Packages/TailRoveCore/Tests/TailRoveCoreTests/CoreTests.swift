import Foundation
import TailRoveCore
#if !CORE_STANDALONE
import XCTest

final class CoreTests: XCTestCase {
    func testPublicAPI() throws { try Contract.check() }
}
#else
@main enum CoreChecks {
    static func main() throws {
        try Contract.check()
        print("TailRoveCore public signaling, display, media and input checks passed")
    }
}
#endif

private enum Contract {
    static func check() throws {
        let endpoint = try Endpoint("desk.example.ts.net")
        let json = #"{"displays":[{"id":"one","primary":true,"width":1440,"height":900,"pixelWidth":2880,"pixelHeight":1800}],"sessions":[]}"#
        let host = try JSONDecoder().decode(RemoteHost.self, from: Data(json.utf8))
        let duplicate = #"{"displays":[{"id":"one"},{"id":"one"}]}"#
        let offer = Offer(sdp: "test", displayID: "one", clientId: "viewer")
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any]
        guard endpoint.url.absoluteString == "https://desk.example.ts.net:7443",
              !SignalingClient(endpoint: endpoint).isLAN,
              (try? Endpoint("http://desk.example.ts.net:7443")) == nil,
              try host.selectedDisplay() == "one", ScreenMode(host.displays[0])?.hiDPI == true,
              (try? JSONDecoder().decode(RemoteHost.self, from: Data(duplicate.utf8))) == nil,
              body?["codec"] as? String == "H264", body?["audio"] as? Bool == false
        else { throw ViewerError("Host validation or offer contract changed") }
        let box = Geometry.fit(CGSize(width: 4, height: 3), in: CGRect(x: 0, y: 0, width: 800, height: 800))
        var pacing = FramePacing()
        guard Geometry.point(.zero, box) == nil,
              let point = Geometry.point(CGPoint(x: 400, y: 400), box),
              Wire.pointer(point, mods: 0, sequence: 1) == Data([1,0,0,128,0,128,1,0,0,0]),
              Wire.text("é") == Data([7,2,0,195,169]),
              pacing.schedule(source: 0, now: 7, mode: .interactive, jitter: 0) == 7,
              HEVCAccessUnit(Data([0,0,1])) == nil, (try? MediaPath.tailOnly("v=0")) == nil,
              RemoteFile.safe("example.txt"), !RemoteFile.safe("../example.txt")
        else { throw ViewerError("Input, media or transfer contract changed") }
    }
}
