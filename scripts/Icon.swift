import AppKit
import SwiftUI

@main struct Icon {
    @MainActor static func main() throws {
        let art = TailRoveMark()
            .frame(width: 424, height: 424)
            .shadow(color: .black.opacity(0.24), radius: 6, y: 5)
            .frame(width: 512, height: 512)
        let renderer = ImageRenderer(content: art)
        for side in [16, 32, 128, 256, 512] {
            for factor in [1,2] {
                renderer.scale = CGFloat(side * factor) / 512
                let name = "icon_\(side)x\(side)" + (factor == 1 ? "" : "@2x") + ".png"
                guard let image = renderer.cgImage,
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name))
            }
        }
    }
}
