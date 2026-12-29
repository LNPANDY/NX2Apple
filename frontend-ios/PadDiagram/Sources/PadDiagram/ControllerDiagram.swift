import SwiftUI

/// Switch labels follow positions on every model. In the tester labels follow GameController.
public struct ControllerDiagram: View {
    let snapshot: PadSnapshot
    let model: PadModel
    let cream: Color
    let switchNames: Bool
    let marked: Set<PadElement>
    let tap: ((PadElement) -> Void)?
    let accessibilityName: (String) -> String
    let value: (PadElement) -> String
    public nonisolated static let design = CGSize(width: 320, height: 220)

    public init(snapshot: PadSnapshot, cream: Color, model: PadModel? = nil, switchNames: Bool = false,
                marked: Set<PadElement> = [], tap: ((PadElement) -> Void)? = nil,
                accessibilityName: @escaping (String) -> String = { $0 },
                value: @escaping (PadElement) -> String = { _ in "" }) {
        self.snapshot = snapshot
        self.model = model ?? snapshot.features.model
        self.cream = cream
        self.switchNames = switchNames
        self.marked = marked
        self.tap = tap
        self.accessibilityName = accessibilityName
        self.value = value
    }

    /// Where each element sits in the design space and how large it is, shared by the drawing, the rings and the hotspots.
    /// The shoulders' frames are their outlines' bounds (`shoulder`).
    public nonisolated static func frame(_ e: PadElement, model: PadModel = .xbox) -> (center: CGPoint, size: CGSize) {
        if let outline = shoulder(e, model: model) {
            let r = outline.boundingRect
            return (CGPoint(x: r.midX, y: r.midY), r.size)
        }
        let c = model.centers
        let stick = CGSize(width: 46, height: 46), face = CGSize(width: 20, height: 20)
        let arm = CGSize(width: 12, height: 12), small = CGSize(width: 14, height: 14)
        return switch e {
        case .leftTrigger, .rightTrigger, .leftBumper, .rightBumper: (.zero, .zero)
        case .leftStick: (c.left, stick)
        case .rightStick: (c.right, stick)
        case .up: (c.pad.offsetBy(dy: -12), arm)
        case .down: (c.pad.offsetBy(dy: 12), arm)
        case .left: (c.pad.offsetBy(dx: -12), arm)
        case .right: (c.pad.offsetBy(dx: 12), arm)
        case .y: (c.face.offsetBy(dy: -22), face)
        case .x: (c.face.offsetBy(dx: -21), face)
        case .b: (c.face.offsetBy(dx: 21), face)
        case .a: (c.face.offsetBy(dy: 22), face)
        case .view: (c.minus, small)
        case .menu: (c.plus, small)
        case .home: (c.home, CGSize(width: 22, height: 22))
        }
    }

    // MARK: The shoulders

    /// A bumper's spine: it runs along the body's upper corner and top edge, a little outside them, so the slab drawn
    /// round it overhangs the body as a real bumper does. The left side, the right one mirrors it.
    private nonisolated static func spinePoints(_ model: PadModel) -> (CGPoint, CGPoint, CGPoint) {
        if model.split { return (CGPoint(x: 21, y: 55), CGPoint(x: 39, y: 37), CGPoint(x: 83, y: 41)) }
        return (CGPoint(x: 40, y: 55), CGPoint(x: 58, y: 35), CGPoint(x: 116, y: 41))
    }
    private nonisolated static let bumperThickness: CGFloat = 13
    /// A trigger: a paddle above and behind the bumper's outer half, tilted out, rounder on top. The left side.
    private nonisolated static let triggerCenter = CGPoint(x: 64, y: 14)
    private nonisolated static let triggerSize = CGSize(width: 34, height: 22)
    nonisolated static let triggerTilt: CGFloat = -10
    private nonisolated static let triggerRadii = (top: CGFloat(11), bottom: CGFloat(5))

    private nonisolated static func isRight(_ e: PadElement) -> Bool { e == .rightBumper || e == .rightTrigger }
    private nonisolated static func mirrored(_ p: CGPoint, _ right: Bool) -> CGPoint { right ? CGPoint(x: design.width - p.x, y: p.y) : p }

    /// A shoulder button's outline in the design space, `grow` points wider all round (for the ring and the hit test), nil
    /// for every other element. The one source of the shoulders' drawing, ring, hotspot and hit test.
    public nonisolated static func shoulder(_ e: PadElement, model: PadModel = .xbox, grow: CGFloat = 0) -> Path? {
        let right = isRight(e)
        switch e {
        case .leftBumper, .rightBumper:
            let (bumperStart, bumperControl, bumperEnd) = spinePoints(model)
            var spine = Path()
            spine.move(to: mirrored(bumperStart, right))
            spine.addQuadCurve(to: mirrored(bumperEnd, right), control: mirrored(bumperControl, right))
            return spine.strokedPath(StrokeStyle(lineWidth: bumperThickness + 2 * grow, lineCap: .round))
        case .leftTrigger, .rightTrigger:
            return paddle(grow: grow).applying(triggerPlacement(e, model))
        default:
            return nil
        }
    }

    /// A trigger's paddle in its own frame: centred on the origin, upright, its base (the edge a pull fills from) at the
    /// bottom, y = +height / 2.
    private nonisolated static func paddle(grow: CGFloat = 0) -> Path {
        let size = CGSize(width: triggerSize.width + 2 * grow, height: triggerSize.height + 2 * grow)
        guard #available(macOS 14, iOS 17, *) else {
            return RoundedRectangle(cornerRadius: 8 + grow)
                .path(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        }
        return UnevenRoundedRectangle(topLeadingRadius: triggerRadii.top + grow, bottomLeadingRadius: triggerRadii.bottom + grow,
                                      bottomTrailingRadius: triggerRadii.bottom + grow, topTrailingRadius: triggerRadii.top + grow,
                                      style: .continuous)
            .path(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
    }

    /// Turns a paddle's own frame into the drawing's: tilted out with the shoulder, then moved to its place.
    private nonisolated static func triggerPlacement(_ e: PadElement, _ model: PadModel) -> CGAffineTransform {
        let right = isRight(e)
        let center = mirrored(model.split ? CGPoint(x: 47, y: 14) : triggerCenter, right)
        return CGAffineTransform(rotationAngle: (right ? -triggerTilt : triggerTilt) * .pi / 180)
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
    }

    /// The pulled part of a trigger, `level` from 0 to 1, in the drawing's space: the paddle cut across its own axis at
    /// that height from its base, so it tilts with the paddle and meets its outline exactly. 0 is empty, 1 the whole paddle.
    public nonisolated static func triggerFill(_ e: PadElement, level: Double, model: PadModel = .xbox) -> Path {
        guard e == .leftTrigger || e == .rightTrigger, level > 0 else { return Path() }
        let outline = paddle()
        guard level < 1 else { return outline.applying(triggerPlacement(e, model)) }
        let h = triggerSize.height, w = triggerSize.width
        // Wider and deeper than the paddle below the cut, so only the cut itself comes from this rectangle.
        let below = Path(CGRect(x: -w, y: h / 2 - h * level, width: 2 * w, height: h * level + h))
        guard #available(macOS 14, iOS 17, *) else { return Path() }
        return outline.intersection(below).applying(triggerPlacement(e, model))
    }

    /// The rest of a trigger, the part of the paddle a pull has not reached.
    public nonisolated static func triggerRest(_ e: PadElement, level: Double, model: PadModel = .xbox) -> Path {
        guard let outline = shoulder(e, model: model) else { return Path() }
        if level >= 1 { return Path() }
        guard #available(macOS 14, iOS 17, *) else { return outline }
        return level > 0 ? outline.subtracting(triggerFill(e, level: level, model: model)) : outline
    }

    /// Where a shoulder's name sits and how it turns: on the bumper's spine, following its slope, in the trigger's middle.
    private nonisolated static func shoulderLabel(_ e: PadElement, model: PadModel) -> (point: CGPoint, angle: CGFloat) {
        let right = isRight(e)
        if e == .leftTrigger || e == .rightTrigger { return (mirrored(model.split ? CGPoint(x: 47, y: 14) : triggerCenter, right), right ? -triggerTilt : triggerTilt) }
        // The spine at t = 0.55, and its slope there.
        let t: CGFloat = 0.55
        let (a, c, b) = spinePoints(model)
        let p = CGPoint(x: (1 - t) * (1 - t) * a.x + 2 * t * (1 - t) * c.x + t * t * b.x,
                        y: (1 - t) * (1 - t) * a.y + 2 * t * (1 - t) * c.y + t * t * b.y)
        let dx = 2 * (1 - t) * (c.x - a.x) + 2 * t * (b.x - c.x), dy = 2 * (1 - t) * (c.y - a.y) + 2 * t * (b.y - c.y)
        let angle = atan2(dy, dx) * 180 / .pi
        return (mirrored(p, right), right ? -angle : angle)
    }

    /// The text on an element: Xbox's names for the test, the Switch names by position on the mapping card.
    private func label(_ e: PadElement) -> String {
        if switchNames || model.nintendo { return e.switchName ?? "" }
        return e.label(on: model)
    }

    public var body: some View {
        GeometryReader { geometry in
            let s = min(geometry.size.width / Self.design.width, geometry.size.height / Self.design.height)
            ZStack(alignment: .topLeading) {
                drawing(s: s)
                ForEach(PadElement.allCases.filter(marked.contains), id: \.self) { ring($0, s: s) }
                if let tap { hotspots(s: s, tap: tap) }
            }
            .frame(width: Self.design.width * s, height: Self.design.height * s)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { point in
                // The nearest button to the touch, so the close face buttons each get the most room a finger can have.
                guard s > 0, let tap, let e = Self.nearest(to: CGPoint(x: point.x / s, y: point.y / s), model: model) else { return }
                tap(e)
            }
            .allowsHitTesting(tap != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The mappable element nearest a point of the design space, within a finger's reach (nil for the body or the Xbox button).
    public nonisolated static func nearest(to point: CGPoint, model: PadModel = .xbox) -> PadElement? {
        let home = model.centers.home
        guard !(model.split && (93...227).contains(point.x)),
              hypot(point.x - home.x, point.y - home.y) > 12,
              !model.playStation || !PadModel.touchpad.contains(point) else { return nil }
        let candidates = PadElement.allCases.filter { $0.switchName != nil }
        let distances = candidates.map { e -> (PadElement, CGFloat) in
            // A shoulder by its outline, not its bounds: the bumper's bounds would cover the body under its curve.
            if shoulder(e, model: model) != nil {
                let reach = stride(from: 0, through: 20, by: 2).first { shoulder(e, model: model, grow: CGFloat($0))?.contains(point) == true }
                return (e, reach.map(CGFloat.init) ?? .infinity)
            }
            let f = frame(e, model: model)
            // To the element's edge, so a wide bumper is as easy to hit at its end as at its middle.
            let dx = max(0, abs(point.x - f.center.x) - f.size.width / 2), dy = max(0, abs(point.y - f.center.y) - f.size.height / 2)
            return (e, hypot(dx, dy))
        }
        guard let best = distances.min(by: { $0.1 < $1.1 }), best.1 <= 18 else { return nil }
        return best.0
    }

    /// One VoiceOver button per mappable element, at least 44 points, over the drawing. Touch goes through the nearest-button tap.
    private func hotspots(s: CGFloat, tap: @escaping (PadElement) -> Void) -> some View {
        ForEach(PadElement.allCases.filter { $0.switchName != nil }, id: \.self) { e in
            let f = Self.frame(e, model: model)
            let button = e.switchName ?? ""
            Color.clear
                .frame(width: max(44, f.size.width * s), height: max(44, f.size.height * s))
                .position(x: f.center.x * s, y: f.center.y * s)
                .accessibilityElement()
                .accessibilityLabel(accessibilityName(button))
                .accessibilityValue(value(e))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { tap(e) }
                .accessibilityIdentifier("padMapping.drawing.\(button)")
        }
    }

    /// A cream ring around a button the mapping changed, in the button's own shape.
    @ViewBuilder private func ring(_ e: PadElement, s: CGFloat) -> some View {
        let f = Self.frame(e, model: model)
        let line = max(1.5, 2 * s)
        let size = CGSize(width: f.size.width + 7, height: f.size.height + 7)
        switch e {
        case .leftBumper, .rightBumper, .leftTrigger, .rightTrigger:
            // The shoulder's own outline, 3.5 points out, as far as the other rings sit from their buttons.
            DesignShape(path: Self.shoulder(e, model: model, grow: 3.5) ?? Path()).stroke(cream, lineWidth: line)
                .frame(width: Self.design.width * s, height: Self.design.height * s)
        case .up, .down, .left, .right:
            place(RoundedRectangle(cornerRadius: 6 * s).stroke(cream, lineWidth: line), center: f.center, size: size, s: s)
        default:
            place(Circle().stroke(cream, lineWidth: line), center: f.center, size: size, s: s)
        }
    }

    @ViewBuilder private func drawing(s: CGFloat) -> some View {
        let c = model.centers
        trigger(.leftTrigger, value: snapshot.leftTrigger, s: s)
        trigger(.rightTrigger, value: snapshot.rightTrigger, s: s)
        PadShell(model: model, features: snapshot.features, cream: cream, scale: s)
        bumper(.leftBumper, s: s)
        bumper(.rightBumper, s: s)
        stick(.leftStick, at: c.left, offset: snapshot.leftStick, s: s)
        stick(.rightStick, at: c.right, offset: snapshot.rightStick, s: s)
        dpad(center: c.pad, s: s)
        ForEach([PadElement.y, .x, .b, .a], id: \.self) { e in
            face(e, at: Self.frame(e, model: model).center, s: s)
        }
        small(.view, symbol: switchNames || model.nintendo ? "minus" : "rectangle.on.rectangle", at: c.minus, s: s)
        small(.menu, symbol: switchNames || model.nintendo ? "plus" : "line.3.horizontal", at: c.plus, s: s)
        home(at: c.home, s: s)
    }
    private static let neutral = Color(white: 0.82)

    private func held(_ e: PadElement) -> Bool { snapshot.pressed.contains(e) }

    private func place(_ view: some View, center: CGPoint, size: CGSize, s: CGFloat) -> some View {
        view.frame(width: size.width * s, height: size.height * s)
            .position(x: center.x * s, y: center.y * s)
    }

    /// The colour of a shoulder at rest: opaque, a step lighter than the body, so a bumper reads in front of the body's edge.
    private static let shoulderIdle = Color(red: 0.17, green: 0.17, blue: 0.18)

    /// A trigger fills from its base as far as it is pulled, and wholly while it is held as a button.
    private func trigger(_ e: PadElement, value: Double, s: CGFloat) -> some View {
        let outline = DesignShape(path: Self.shoulder(e, model: model) ?? Path())
        let level = max(0, min(1, held(e) && value < 0.05 ? 1 : value))
        let on = level > 0.05
        let nameAt = Self.shoulderLabel(e, model: model)
        // The pulled part and the rest, cut along the paddle's own axis and bounded by its outline (Self.triggerFill).
        let pulled = DesignShape(path: Self.triggerFill(e, level: level, model: model)), rest = DesignShape(path: Self.triggerRest(e, level: level, model: model))
        func name(_ color: Color) -> some View {
            Text(label(e)).font(Font.system(size: 10.5 * s, weight: .heavy)).foregroundStyle(color)
                .rotationEffect(.degrees(nameAt.angle))
                .position(x: nameAt.point.x * s, y: nameAt.point.y * s)
        }
        return ZStack(alignment: .topLeading) {
            rest.fill(Self.shoulderIdle)
            pulled.fill(cream)
            // The name in white over the rest and in black over the pulled part, split by the same tilted cut.
            name(.white.opacity(0.75)).mask { rest.fill() }
            name(.black).mask { pulled.fill() }
            outline.stroke(Color.white.opacity(on ? 0.9 : 0.4), lineWidth: max(1, 1.4 * s))
        }
        .frame(width: Self.design.width * s, height: Self.design.height * s)
    }

    /// A bumper: a slab along the body's top edge, over it. Cream while held.
    private func bumper(_ e: PadElement, s: CGFloat) -> some View {
        let on = held(e)
        let outline = DesignShape(path: Self.shoulder(e, model: model) ?? Path())
        let name = Self.shoulderLabel(e, model: model)
        return ZStack(alignment: .topLeading) {
            outline.fill(on ? cream : Self.shoulderIdle)
            outline.stroke(Color.white.opacity(on ? 0.9 : 0.4), lineWidth: max(1, 1.4 * s))
            Text(label(e)).font(Font.system(size: 9.5 * s, weight: .heavy)).foregroundStyle(on ? .black : .white.opacity(0.75))
                .rotationEffect(.degrees(name.angle))
                .position(x: name.point.x * s, y: name.point.y * s)
        }
        .frame(width: Self.design.width * s, height: Self.design.height * s)
    }

    private func stick(_ e: PadElement, at c: CGPoint, offset: CGPoint, s: CGFloat) -> some View {
        let on = held(e)
        let moved = hypot(offset.x, offset.y) > 0.15
        return ZStack {
            place(Circle().fill(Color.black.opacity(0.35)).overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: max(1, s))),
                  center: c, size: CGSize(width: 46, height: 46), s: s)
            place(Circle().fill(on ? cream : Color(white: moved ? 0.42 : 0.26))
                    .overlay(Circle().stroke(Color.white.opacity(on || moved ? 0.9 : 0.4), lineWidth: max(1, 1.4 * s)))
                    .overlay {
                        if switchNames { Text(verbatim: e.switchName ?? "").font(.system(size: 9 * s, weight: .heavy)).foregroundStyle(on ? .black : .white.opacity(0.7)) }
                    },
                  center: CGPoint(x: c.x + offset.x * 10, y: c.y - offset.y * 10), size: CGSize(width: 30, height: 30), s: s)
        }
    }

    private func dpad(center c: CGPoint, s: CGFloat) -> some View {
        let arms: [(PadElement, CGFloat, CGFloat)] = [(.up, 0, -12), (.down, 0, 12), (.left, -12, 0), (.right, 12, 0)]
        return ZStack {
            place(RoundedRectangle(cornerRadius: 3 * s).fill(Color.white.opacity(0.10)), center: c, size: CGSize(width: 12, height: 12), s: s)
            ForEach(arms, id: \.0) { e, dx, dy in
                place(RoundedRectangle(cornerRadius: 3 * s).fill(held(e) ? cream : Color.white.opacity(0.10))
                        .overlay(RoundedRectangle(cornerRadius: 3 * s).stroke(Color.white.opacity(held(e) ? 0.9 : 0.35), lineWidth: max(1, s))),
                      center: CGPoint(x: c.x + dx, y: c.y + dy), size: CGSize(width: 12, height: 12), s: s)
            }
        }
    }

    private func face(_ e: PadElement, at c: CGPoint, s: CGFloat) -> some View {
        let on = held(e)
        return place(
            ZStack {
                Circle().fill(on ? cream : Color.black.opacity(0.35))
                Circle().stroke(on ? Color.white.opacity(0.9) : Self.neutral.opacity(0.8), lineWidth: max(1, 1.5 * s))
                Text(label(e)).font(Font.system(size: 11 * s, weight: .heavy)).foregroundStyle(on ? .black : Self.neutral)
            }
            .shadow(color: on ? cream.opacity(0.6) : .clear, radius: 8 * s),
            center: c, size: CGSize(width: 20, height: 20), s: s)
    }

    private func small(_ e: PadElement, symbol: String, at c: CGPoint, s: CGFloat) -> some View {
        let on = held(e)
        return place(
            ZStack {
                Circle().fill(on ? cream : Color.black.opacity(0.35))
                Circle().stroke(Color.white.opacity(on ? 0.9 : 0.35), lineWidth: max(1, s))
                Image(systemName: symbol).font(.system(size: 6 * s, weight: .bold)).foregroundStyle(on ? .black : .white.opacity(0.7))
            },
            center: c, size: CGSize(width: 14, height: 14), s: s)
    }

    private func home(at c: CGPoint, s: CGFloat) -> some View {
        let on = held(.home)
        return place(
            ZStack {
                Circle().fill(on ? cream : Color.black.opacity(0.35))
                Circle().stroke(Color.white.opacity(on ? 0.9 : 0.45), lineWidth: max(1, 1.4 * s))
                Image(systemName: model == .xbox ? "xmark" : "house.fill").font(.system(size: 8 * s, weight: .heavy)).foregroundStyle(on ? .black : .white.opacity(0.75))
            },
            center: c, size: CGSize(width: 22, height: 22), s: s)
    }
}

/// A path of the drawing's design space, scaled to the rect it is drawn in (the whole drawing).
struct DesignShape: Shape {
    let path: Path
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / ControllerDiagram.design.width, sy = rect.height / ControllerDiagram.design.height
        return path.applying(CGAffineTransform(scaleX: sx, y: sy).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}
