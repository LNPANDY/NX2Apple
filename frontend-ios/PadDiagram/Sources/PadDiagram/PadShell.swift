import SwiftUI

/// The outline of an Xbox controller: a broad top, the two grips curving down and in, a shallow bottom between them.
private struct XboxBody: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / ControllerDiagram.design.width, sy = rect.height / ControllerDiagram.design.height
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var path = Path()
        path.move(to: p(160, 46))
        path.addCurve(to: p(262, 44), control1: p(200, 46), control2: p(236, 36))
        path.addCurve(to: p(310, 150), control1: p(292, 54), control2: p(304, 100))
        path.addCurve(to: p(268, 212), control1: p(318, 196), control2: p(296, 220))
        path.addCurve(to: p(214, 168), control1: p(244, 206), control2: p(232, 172))
        path.addCurve(to: p(160, 162), control1: p(196, 164), control2: p(178, 162))
        path.addCurve(to: p(106, 168), control1: p(142, 162), control2: p(124, 164))
        path.addCurve(to: p(52, 212), control1: p(88, 172), control2: p(76, 206))
        path.addCurve(to: p(10, 150), control1: p(24, 220), control2: p(2, 196))
        path.addCurve(to: p(58, 44), control1: p(16, 100), control2: p(28, 54))
        path.addCurve(to: p(160, 46), control1: p(84, 36), control2: p(120, 46))
        path.closeSubpath()
        return path
    }
}

extension CGPoint {
    func offsetBy(dx: CGFloat = 0, dy: CGFloat = 0) -> CGPoint { CGPoint(x: x + dx, y: y + dy) }
}

extension PadModel {
    struct Centers {
        let left, right, pad, face, minus, plus, home: CGPoint
    }

    static let touchpad = CGRect(x: 121, y: 55, width: 78, height: 43)

    var centers: Centers {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        switch self {
        case .xbox:
            return Centers(left: p(88, 92), right: p(202, 140), pad: p(118, 140), face: p(240, 92),
                           minus: p(138, 92), plus: p(182, 92), home: p(160, 60))
        case .dualShock, .dualSense:
            return Centers(left: p(111, 137), right: p(209, 137), pad: p(68, 96), face: p(252, 96),
                           minus: p(105, 67), plus: p(215, 67), home: p(160, 126))
        case .pro, .pro2:
            return Centers(left: p(74, 91), right: p(206, 140), pad: p(114, 140), face: p(246, 91),
                           minus: p(122, 70), plus: p(198, 70), home: p(181, 98))
        case .grip, .joyCons, .joyCons2:
            return Centers(left: p(47, 97), right: p(273, 159), pad: p(47, 154), face: p(273, 96),
                           minus: p(75, 63), plus: p(245, 63), home: p(251, 192))
        case .generic:
            return Centers(left: p(106, 137), right: p(214, 137), pad: p(61, 99), face: p(259, 99),
                           minus: p(127, 89), plus: p(193, 89), home: p(160, 89))
        }
    }

    /// Mirror one side of the housing to keep the grips symmetrical.
    var housing: Path {
        var path = Path()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        switch self {
        case .xbox:
            return XboxBody().path(in: CGRect(origin: .zero, size: ControllerDiagram.design))
        case .generic:
            path.addRoundedRect(in: CGRect(x: 11, y: 44, width: 298, height: 129), cornerSize: CGSize(width: 60, height: 60))
            return path
        case .grip, .joyCons, .joyCons2:
            let radius: CGFloat = self == .grip ? 22 : 9
            path.move(to: p(10, 91))
            path.addQuadCurve(to: p(60, 43), control: p(10, 43))
            path.addLine(to: p(92 - radius, 43))
            path.addQuadCurve(to: p(92, 43 + radius), control: p(92, 43))
            path.addLine(to: p(92, 210 - radius))
            path.addQuadCurve(to: p(92 - radius, 210), control: p(92, 210))
            path.addLine(to: p(60, 210))
            path.addQuadCurve(to: p(10, 162), control: p(10, 210))
        case .dualSense, .dualShock:
            path.move(to: p(160, 44))
            path.addCurve(to: p(41, 56), control1: p(124, 44), control2: p(64, 32))
            path.addCurve(to: p(18, 202), control1: p(12, 83), control2: p(2, 190))
            path.addCurve(to: p(86, 149), control1: p(45, 226), control2: p(66, 166))
            path.addQuadCurve(to: p(134, 151), control: p(111, 179))
            path.addLine(to: p(160, 151))
        case .pro, .pro2:
            path.move(to: p(160, 42))
            path.addCurve(to: p(34, 63), control1: p(108, 42), control2: p(55, 32))
            path.addCurve(to: p(11, 191), control1: p(15, 91), control2: p(7, 153))
            path.addCurve(to: p(85, 174), control1: p(20, 233), control2: p(63, 207))
            path.addQuadCurve(to: p(160, 169), control: p(116, 161))
        }
        let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0)
        if split { path.closeSubpath() }
        path.addPath(path, transform: mirror)
        return path
    }
}

struct PadShell: View {
    let model: PadModel
    let features: PadFeatures
    let cream: Color
    let scale: CGFloat
    var rear = false

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
                Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r)
            }
            func panel(_ path: Path, _ color: Color, line: Double = 0.35) {
                context.fill(path, with: .color(color))
                context.stroke(path, with: .color(.white.opacity(line)), lineWidth: 1.5)
            }
            if model == .grip {
                panel(box(70, 77, 180, 100, 12), .black)
                panel(box(91, 82, 138, 90, 8), Color(white: 0.09), line: 0.15)
                context.fill(box(209, 111, 6, 30, 3), with: .color(.black))
                context.fill(box(140, 165, 40, 2, 1), with: .color(.white.opacity(0.4)))
            }
            let body = model.housing
            panel(body, Color(white: 0.115))
            context.clip(to: body)
            if model.split && model != .grip {
                context.fill(box(0, 0, 94, 220, 0), with: .color(.cyan.opacity(0.24)))
                context.fill(box(226, 0, 94, 220, 0), with: .color(.red.opacity(0.28)))
            } else if model == .dualSense || model == .pro || model == .pro2 {
                for right in [false, true] {
                    var wing = Path()
                    wing.move(to: CGPoint(x: 0, y: 20))
                    wing.addLine(to: CGPoint(x: model.playStation ? 105 : 53, y: 20))
                    wing.addQuadCurve(to: CGPoint(x: 45, y: 220), control: CGPoint(x: model.playStation ? 75 : 31, y: 142))
                    wing.addLine(to: CGPoint(x: 0, y: 220))
                    if right { wing = wing.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0)) }
                    context.fill(wing, with: .color(.white.opacity(model.playStation ? 0.19 : 0.08)))
                }
            }
            guard !rear else { return }
            if model.playStation {
                let touch = PadModel.touchpad
                panel(Path(roundedRect: touch, cornerRadius: 8), features.clicked ? cream : Color(white: 0.19))
                if let rgb = features.light {
                    context.fill(box(128, 48, 64, 4, 2), with: .color(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))))
                }
                for point in features.touches {
                    context.fill(box(156 + point.x * 33, 72 - point.y * 16, 8, 8, 4), with: .color(features.clicked ? .black : cream))
                }
            } else if model == .pro || model == .pro2 {
                panel(box(133, 92, 12, 12, 2), .black.opacity(0.4))
            }
        }
        .frame(width: 320 * scale, height: 220 * scale)
    }
}
