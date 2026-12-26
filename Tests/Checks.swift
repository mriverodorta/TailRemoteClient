@testable import TailRoveCore
import CoreGraphics
import Foundation

@main struct Checks {
    static func main() throws {
        let valid = try Endpoint(" desk.example.ts.net ")
        precondition(valid.url.absoluteString == "https://desk.example.ts.net:7443")
        for bad in ["http://desk.example.ts.net", "https://desk.example.ts.net/?token=secret",
                    "https://name@desk.example.ts.net", "https://desk.ts.net.evil.org", "desk.example.ts.net/path",
                    "https://desk.example.ts.net#secret", "desk.example.ts.net:65536", ""] {
            precondition((try? Endpoint(bad)) == nil)
        }
        let rect = Geometry.fit(CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 800, height: 600))
        precondition(rect == CGRect(x: 0, y: 75, width: 800, height: 450))
        precondition(Geometry.point(CGPoint(x: 345, y: 40), rect) == nil)
        let center = Geometry.point(CGPoint(x: 400, y: 300), rect)!
        precondition(center == Point(x: 32768, y: 32768))
        let edge = Geometry.point(CGPoint(x: 900, y: -3), rect, clamp: true)!
        precondition(edge == Point(x: 65535, y: 0))
        precondition(Wire.key("KeyA", down: true, mods: 8) == Data([5,8,0,4,75,101,121,65]))
        precondition(Wire.pointer(edge, button: 2, down: false, mods: 0, sequence: 258)
                     == Data([3,0,2,255,255,0,0,2,1,0,0]))
        precondition(Wire.wheel(center, dx: 1, dy: -2, mods: 4, pixel: true)
                     == Data([4,4,3,0,128,0,128,0,0,128,63,0,0,0,192]))
        let json = Data(#"{"displays":[{"id":"a"},{"id":"b","primary":true}]}"#.utf8)
        let host = try JSONDecoder().decode(Host.self, from: json)
        let display = try host.selectedDisplay()
        precondition(display == "b")
        print("Address, display, geometry and input checks passed")
    }
}
