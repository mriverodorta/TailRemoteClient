import SwiftUI

struct DisplayArt: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 240, y: size.height / 160)
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
                Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r)
            }
            let ink = Color(red: 0.09, green: 0.14, blue: 0.25)
            context.fill(box(96,116,48,29,5), with: .linearGradient(Gradient(colors: [.gray,.gray.opacity(0.5)]),
                                                                    startPoint: CGPoint(x: 120,y: 120), endPoint: CGPoint(x: 120,y: 145)))
            context.fill(box(80,141,80,5,2.5), with: .color(.gray))
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: ink.opacity(0.24), radius: 9, y: 5))
                layer.fill(box(24,10,192,116,12), with: .color(ink))
            }
            context.drawLayer { screen in
                screen.clip(to: box(29,15,182,106,8))
                screen.fill(box(29,15,182,106,8), with: .linearGradient(
                    Gradient(colors: [Color(red: 0.19, green: 0.36, blue: 0.96), .cyan, .mint]),
                    startPoint: CGPoint(x: 80,y: 15), endPoint: CGPoint(x: 130,y: 116)))
                screen.fill(Path(ellipseIn: CGRect(x: 135, y: 32, width: 37, height: 37)),
                            with: .color(.white.opacity(0.88)))
                func ridge(_ heights: [CGFloat], _ color: Color) {
                    var path = Path()
                    path.move(to: CGPoint(x: 25,y: 130))
                    for (i,h) in heights.enumerated() {
                        path.addLine(to: CGPoint(x: 25 + i * 19, y: Int(h)))
                    }
                    path.addLine(to: CGPoint(x: 215,y: 130))
                    path.closeSubpath()
                    screen.fill(path, with: .color(color))
                }
                ridge([85,71,84,69,48,64,77,66,54,73,48], .blue.opacity(0.67))
                ridge([54,69,62,74,89,79,86,78,69,82,66], .indigo.opacity(0.8))
                ridge([69,77,90,94,102,95,91,98,87,83,75], ink.opacity(0.86))
            }
            var cursor = Path()
            cursor.move(to: CGPoint(x: 171,y: 84))
            for (x,y) in [(185,133),(194,118),(209,134),(220,123),(204,108),(220,99)] {
                cursor.addLine(to: CGPoint(x: x, y: y))
            }
            cursor.closeSubpath()
            context.fill(cursor, with: .color(ink))
            context.stroke(cursor, with: .color(.white), style: StrokeStyle(lineWidth: 3.5, lineJoin: .round))
        }
        .frame(width: 220, height: 147)
        .accessibilityHidden(true)
    }
}
