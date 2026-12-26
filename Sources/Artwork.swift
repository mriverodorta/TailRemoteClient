import SwiftUI

/// The same folded R as Brand/TailRove.svg. Keep the tile legible down to 16 points.
struct TailRoveMark: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 256
            context.translateBy(x: (size.width - 256 * scale) / 2, y: (size.height - 256 * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            func color(_ hex: Int) -> Color {
                Color(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                      blue: Double(hex & 255) / 255)
            }
            let tile = Path(roundedRect: CGRect(x: 0, y: 0, width: 256, height: 256), cornerRadius: 62)
            context.fill(tile, with: .linearGradient(Gradient(colors: [color(0x43284F), color(0x180F28)]),
                startPoint: .zero, endPoint: CGPoint(x: 102, y: 256)))
            var fold = Path()
            fold.move(to: CGPoint(x: 98, y: 134))
            fold.addLine(to: CGPoint(x: 145, y: 117))
            fold.addLine(to: CGPoint(x: 204, y: 206))
            fold.addLine(to: CGPoint(x: 169, y: 206))
            fold.addQuadCurve(to: CGPoint(x: 146, y: 194), control: CGPoint(x: 154, y: 206))
            fold.closeSubpath()
            context.fill(fold, with: .linearGradient(Gradient(colors: [color(0xB62763), color(0xFF6786)]),
                startPoint: CGPoint(x: 98, y: 117), endPoint: CGPoint(x: 193, y: 170)))
            var wing = Path()
            wing.move(to: CGPoint(x: 42, y: 206))
            wing.addLine(to: CGPoint(x: 88, y: 77))
            wing.addLine(to: CGPoint(x: 59, y: 77))
            wing.addLine(to: CGPoint(x: 65, y: 61))
            wing.addQuadCurve(to: CGPoint(x: 88, y: 47), control: CGPoint(x: 70, y: 47))
            wing.addLine(to: CGPoint(x: 156, y: 47))
            wing.addCurve(to: CGPoint(x: 170, y: 146), control1: CGPoint(x: 222, y: 47), control2: CGPoint(x: 228, y: 123))
            wing.addLine(to: CGPoint(x: 110, y: 169))
            wing.addLine(to: CGPoint(x: 123, y: 132))
            wing.addLine(to: CGPoint(x: 154, y: 120))
            wing.addCurve(to: CGPoint(x: 151, y: 77), control1: CGPoint(x: 178, y: 111), control2: CGPoint(x: 177, y: 77))
            wing.addLine(to: CGPoint(x: 127, y: 77))
            wing.addLine(to: CGPoint(x: 88, y: 186))
            wing.addQuadCurve(to: CGPoint(x: 62, y: 206), control: CGPoint(x: 81, y: 206))
            wing.closeSubpath()
            context.fill(wing, with: .linearGradient(Gradient(stops: [
                .init(color: color(0xFFF1BB), location: 0), .init(color: color(0xFFAF61), location: 0.58),
                .init(color: color(0xFF6758), location: 1)
            ]), startPoint: CGPoint(x: 42, y: 47), endPoint: CGPoint(x: 194, y: 174)))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct DisplayArt: View {
    var body: some View {
        TailRoveMark().frame(width: 124, height: 124)
            .shadow(color: .black.opacity(0.16), radius: 6, y: 4)
            .frame(width: 220, height: 147)
    }
}
