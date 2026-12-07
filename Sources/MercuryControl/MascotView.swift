import MercuryCore
import SwiftUI

/// Mercury's mascot: a small turtle, drawn in code and seen from the side. It bobs while idle,
/// nods with its mouth open while hearing, looks up while thinking, and paddles while acting.
struct MascotView: View {
    let status: AssistantStatus

    var body: some View {
        TimelineView(.animation(minimumInterval: status == .listening ? 1 / 8 : 1 / 30, paused: status.isMuted)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                draw(in: &gc, size: size, time: t)
            }
        }
        .animation(.spring(duration: 0.4), value: status)
        .accessibilityLabel("Mercury: \(status.title)")
    }

    /// Shell (light, dark, plate lines) and skin colours for the current status.
    private var palette: (shellLight: Color, shellDark: Color, plates: Color, skin: Color) {
        switch status {
        case .error:
            (Color(red: 1.0, green: 0.6, blue: 0.55), Color(red: 0.8, green: 0.25, blue: 0.28),
             Color(red: 0.55, green: 0.12, blue: 0.15), Color(red: 1.0, green: 0.72, blue: 0.68))
        case .muted:
            (Color(white: 0.78), Color(white: 0.55), Color(white: 0.4), Color(white: 0.82))
        default:
            (Color(red: 0.55, green: 0.82, blue: 0.45), Color(red: 0.2, green: 0.55, blue: 0.3),
             Color(red: 0.1, green: 0.36, blue: 0.2), Color(red: 0.62, green: 0.88, blue: 0.62))
        }
    }

    private func draw(in gc: inout GraphicsContext, size: CGSize, time t: Double) {
        let side = min(size.width, size.height)
        let bob = sin(t * (status == .hearing ? 6 : 2)) * side * 0.025
        let colors = palette
        let ink = Color.black.opacity(0.8)

        // Body geometry: the shell sits a little left of centre so the head fits on the right.
        let shellWidth = side * 0.62, shellHeight = side * 0.38
        let shellBase = CGPoint(x: size.width * 0.44, y: size.height * 0.62 + bob)
        let shellRect = CGRect(x: shellBase.x - shellWidth / 2, y: shellBase.y - shellHeight,
                               width: shellWidth, height: shellHeight)

        // Flippers: two front, two back, paddling while acting.
        let paddle = sin(t * (status == .acting ? 14 : 3)) * (status == .acting ? 0.35 : 0.12)
        for (index, x) in [shellRect.minX + shellWidth * 0.2, shellRect.maxX - shellWidth * 0.18].enumerated() {
            let swing = (index == 0 ? 1 : -1) * paddle
            var leg = Path()
            let top = CGPoint(x: x, y: shellBase.y - side * 0.02)
            leg.move(to: top)
            leg.addQuadCurve(to: CGPoint(x: x + side * (0.1 + swing * 0.2), y: top.y + side * 0.14),
                             control: CGPoint(x: x + side * (0.16 + swing * 0.15), y: top.y + side * 0.02))
            leg.addQuadCurve(to: CGPoint(x: x - side * 0.04, y: top.y + side * 0.03),
                             control: CGPoint(x: x - side * 0.02, y: top.y + side * 0.12))
            leg.closeSubpath()
            gc.fill(leg, with: .color(colors.skin))
            gc.stroke(leg, with: .color(colors.shellDark.opacity(0.6)), lineWidth: max(1, side * 0.012))
        }

        // Tail.
        var tail = Path()
        tail.move(to: CGPoint(x: shellRect.minX + side * 0.04, y: shellBase.y - side * 0.05))
        tail.addLine(to: CGPoint(x: shellRect.minX - side * 0.08, y: shellBase.y - side * 0.01))
        tail.addLine(to: CGPoint(x: shellRect.minX + side * 0.05, y: shellBase.y - side * 0.0))
        tail.closeSubpath()
        gc.fill(tail, with: .color(colors.skin))

        // Head and neck: nods while hearing, tilts up while thinking.
        let nod: Double = status == .hearing ? sin(t * 8) * side * 0.025 : 0
        let lift: Double = status == .thinking ? -side * 0.06 : 0
        let headRadius = side * 0.13
        let headCenter = CGPoint(x: shellRect.maxX + side * 0.06, y: shellBase.y - side * 0.12 + nod + lift)
        var neck = Path()
        neck.move(to: CGPoint(x: shellRect.maxX - side * 0.08, y: shellBase.y - side * 0.03))
        neck.addQuadCurve(to: CGPoint(x: headCenter.x - headRadius * 0.4, y: headCenter.y + headRadius * 0.75),
                          control: CGPoint(x: shellRect.maxX + side * 0.02, y: shellBase.y - side * 0.02))
        neck.addLine(to: CGPoint(x: headCenter.x - headRadius * 0.6, y: headCenter.y - headRadius * 0.3))
        neck.addQuadCurve(to: CGPoint(x: shellRect.maxX - side * 0.1, y: shellBase.y - side * 0.12),
                          control: CGPoint(x: shellRect.maxX - side * 0.02, y: headCenter.y))
        neck.closeSubpath()
        gc.fill(neck, with: .color(colors.skin))
        let head = Path(ellipseIn: CGRect(x: headCenter.x - headRadius * 1.1, y: headCenter.y - headRadius,
                                          width: headRadius * 2.2, height: headRadius * 2))
        gc.fill(head, with: .color(colors.skin))
        gc.stroke(head, with: .color(colors.shellDark.opacity(0.5)), lineWidth: max(1, side * 0.01))

        // Eye: blinks every few seconds, squints while acting, looks up while thinking.
        let blinking = t.truncatingRemainder(dividingBy: 4.2) < 0.12
        let squint = status == .acting
        let eyeCenter = CGPoint(x: headCenter.x + headRadius * 0.35, y: headCenter.y - headRadius * 0.25 + (status == .thinking ? -headRadius * 0.12 : 0))
        let eyeWidth = headRadius * 0.42
        let eyeHeight = blinking ? headRadius * 0.06 : (squint ? headRadius * 0.16 : headRadius * 0.48)
        gc.fill(Path(ellipseIn: CGRect(x: eyeCenter.x - eyeWidth / 2, y: eyeCenter.y - eyeHeight / 2, width: eyeWidth, height: eyeHeight)),
                with: .color(ink))
        if !blinking && !squint {
            gc.fill(Path(ellipseIn: CGRect(x: eyeCenter.x, y: eyeCenter.y - eyeHeight * 0.3, width: eyeWidth * 0.35, height: eyeWidth * 0.35)),
                    with: .color(.white))
        }

        // Mouth: open "o" while hearing, a smile otherwise, flat when muted or in error.
        let mouthStart = CGPoint(x: headCenter.x + headRadius * 0.2, y: headCenter.y + headRadius * 0.38)
        let mouthEnd = CGPoint(x: headCenter.x + headRadius * 0.95, y: headCenter.y + headRadius * 0.28)
        let lineWidth = max(1.5, side * 0.018)
        switch status {
        case .hearing:
            let open = headRadius * (0.22 + 0.12 * abs(sin(t * 10)))
            gc.fill(Path(ellipseIn: CGRect(x: headCenter.x + headRadius * 0.55 - open / 2, y: headCenter.y + headRadius * 0.38 - open / 2,
                                           width: open, height: open)), with: .color(ink))
        case .muted, .error:
            var mouth = Path()
            mouth.move(to: mouthStart)
            mouth.addLine(to: mouthEnd)
            gc.stroke(mouth, with: .color(ink), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        default:
            var mouth = Path()
            mouth.move(to: mouthStart)
            mouth.addQuadCurve(to: mouthEnd, control: CGPoint(x: headCenter.x + headRadius * 0.6, y: headCenter.y + headRadius * 0.6))
            gc.stroke(mouth, with: .color(ink), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        }

        // Shell: a dome with a rim, and a few plates.
        var dome = Path()
        dome.move(to: CGPoint(x: shellRect.minX, y: shellBase.y))
        dome.addCurve(to: CGPoint(x: shellRect.maxX, y: shellBase.y),
                      control1: CGPoint(x: shellRect.minX + shellWidth * 0.05, y: shellRect.minY - shellHeight * 0.3),
                      control2: CGPoint(x: shellRect.maxX - shellWidth * 0.05, y: shellRect.minY - shellHeight * 0.3))
        dome.closeSubpath()
        gc.fill(dome, with: .linearGradient(Gradient(colors: [colors.shellLight, colors.shellDark]),
                                            startPoint: CGPoint(x: shellBase.x, y: shellRect.minY),
                                            endPoint: CGPoint(x: shellBase.x, y: shellBase.y)))
        var plates = gc
        plates.clip(to: dome)
        let plateStroke = StrokeStyle(lineWidth: max(1, side * 0.014), lineCap: .round, lineJoin: .round)
        // A centre plate and two side plates, as rounded arcs.
        let centre = CGRect(x: shellBase.x - shellWidth * 0.17, y: shellRect.minY + shellHeight * 0.18,
                            width: shellWidth * 0.34, height: shellHeight * 0.55)
        plates.stroke(Path(roundedRect: centre, cornerRadius: shellWidth * 0.08), with: .color(colors.plates.opacity(0.7)), style: plateStroke)
        for direction in [-1.0, 1.0] {
            var seam = Path()
            let x = shellBase.x + direction * shellWidth * 0.17
            seam.move(to: CGPoint(x: x, y: centre.midY))
            seam.addLine(to: CGPoint(x: x + direction * shellWidth * 0.26, y: centre.midY - shellHeight * 0.05))
            seam.move(to: CGPoint(x: x, y: centre.maxY - shellHeight * 0.05))
            seam.addLine(to: CGPoint(x: x + direction * shellWidth * 0.12, y: shellBase.y))
            plates.stroke(seam, with: .color(colors.plates.opacity(0.7)), style: plateStroke)
        }
        // Rim along the bottom of the shell.
        let rim = Path(roundedRect: CGRect(x: shellRect.minX - side * 0.01, y: shellBase.y - side * 0.035,
                                           width: shellWidth + side * 0.02, height: side * 0.05), cornerRadius: side * 0.025)
        gc.fill(rim, with: .color(colors.shellDark))
    }
}
