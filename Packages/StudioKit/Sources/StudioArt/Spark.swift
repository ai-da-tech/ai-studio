import SwiftUI

/// The brand's four-point star, the dot over «i» in the ai-da mark.
struct Spark: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: c.x + x * r, y: c.y + y * r) }
        var path = Path()
        path.move(to: p(0, -1))
        path.addCurve(to: p(1, 0), control1: p(0.12, -0.12), control2: p(0.12, -0.12))
        path.addCurve(to: p(0, 1), control1: p(0.12, 0.12), control2: p(0.12, 0.12))
        path.addCurve(to: p(-1, 0), control1: p(-0.12, 0.12), control2: p(-0.12, 0.12))
        path.addCurve(to: p(0, -1), control1: p(-0.12, -0.12), control2: p(-0.12, -0.12))
        path.closeSubpath()
        return path
    }
}
