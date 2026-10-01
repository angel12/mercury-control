import MercuryCore
import SwiftUI

/// Mercury's mascot: a small round blob, drawn in code. It bobs while idle, puffs up while
/// hearing, looks up while thinking, and squints while acting.
struct MascotView: View {
    let status: AssistantStatus

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                draw(in: &gc, size: size, time: t)
            }
        }
        .animation(.spring(duration: 0.4), value: status)
        .accessibilityLabel("Mercury: \(status.title)")
    }

    private var bodyColors: (Color, Color) {
        switch status {
        case .error: (Color(red: 1.0, green: 0.55, blue: 0.5), Color(red: 0.85, green: 0.25, blue: 0.3))
        case .muted: (Color(white: 0.75), Color(white: 0.5))
        default: (Color(red: 0.55, green: 0.85, blue: 1.0), Color(red: 0.25, green: 0.45, blue: 0.95))
        }
    }

    private func draw(in gc: inout GraphicsContext, size: CGSize, time t: Double) {
        let side = min(size.width, size.height)
        let bobSpeed = status == .hearing ? 6.0 : 2.0
        let bob = sin(t * bobSpeed) * side * 0.03
        let puff: Double = switch status {
        case .hearing: 1.0 + 0.04 * sin(t * 12)
        case .thinking: 0.96
        default: 0.92
        }
        let r = side * 0.36 * puff
        let center = CGPoint(x: size.width / 2, y: size.height / 2 + bob)

        // Side fins, flapping.
        let flap = sin(t * (status == .acting ? 14 : 4)) * 0.25
        for dir in [-1.0, 1.0] {
            var fin = Path()
            let base = CGPoint(x: center.x + dir * r * 0.9, y: center.y + r * 0.1)
            fin.move(to: base)
            fin.addQuadCurve(
                to: CGPoint(x: base.x + dir * r * 0.45, y: base.y + r * (0.35 + flap)),
                control: CGPoint(x: base.x + dir * r * 0.5, y: base.y - r * 0.2)
            )
            fin.closeSubpath()
            gc.fill(fin, with: .color(bodyColors.1.opacity(0.9)))
        }

        // Body with a soft vertical gradient and tiny spines.
        let bodyRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        let spines = 14
        for i in 0..<spines {
            let a = Double(i) / Double(spines) * .pi * 2 + t * 0.2
            let inner = CGPoint(x: center.x + cos(a) * r * 0.92, y: center.y + sin(a) * r * 0.92)
            let outer = CGPoint(x: center.x + cos(a) * r * 1.12 * puff, y: center.y + sin(a) * r * 1.12 * puff)
            var spine = Path()
            spine.move(to: inner)
            spine.addLine(to: outer)
            gc.stroke(spine, with: .color(bodyColors.1.opacity(0.7)), lineWidth: max(1, side * 0.015))
        }
        gc.fill(
            Path(ellipseIn: bodyRect),
            with: .linearGradient(
                Gradient(colors: [bodyColors.0, bodyColors.1]),
                startPoint: CGPoint(x: center.x, y: bodyRect.minY),
                endPoint: CGPoint(x: center.x, y: bodyRect.maxY)
            )
        )

        // Eyes: blink every few seconds; look up while thinking.
        let blinking = t.truncatingRemainder(dividingBy: 4.2) < 0.12
        let squint = status == .acting
        let eyeH = blinking ? r * 0.04 : (squint ? r * 0.12 : r * 0.26)
        let lookY: Double = status == .thinking ? -r * 0.12 : 0
        for dir in [-1.0, 1.0] {
            let eyeCenter = CGPoint(x: center.x + dir * r * 0.36, y: center.y - r * 0.12 + lookY)
            let eye = CGRect(x: eyeCenter.x - r * 0.13, y: eyeCenter.y - eyeH / 2, width: r * 0.26, height: eyeH)
            gc.fill(Path(ellipseIn: eye), with: .color(.black.opacity(0.85)))
            if !blinking && !squint {
                let shine = CGRect(x: eyeCenter.x - r * 0.02, y: eyeCenter.y - eyeH * 0.32, width: r * 0.08, height: r * 0.08)
                gc.fill(Path(ellipseIn: shine), with: .color(.white))
            }
        }

        // Mouth: small "o" while hearing, smile otherwise, flat when muted/error.
        var mouth = Path()
        let mouthY = center.y + r * 0.32
        switch status {
        case .hearing:
            let open = r * (0.1 + 0.05 * abs(sin(t * 10)))
            mouth.addEllipse(in: CGRect(x: center.x - open / 2, y: mouthY - open / 2, width: open, height: open))
            gc.fill(mouth, with: .color(.black.opacity(0.75)))
        case .muted, .error:
            mouth.move(to: CGPoint(x: center.x - r * 0.12, y: mouthY))
            mouth.addLine(to: CGPoint(x: center.x + r * 0.12, y: mouthY))
            gc.stroke(mouth, with: .color(.black.opacity(0.7)), style: StrokeStyle(lineWidth: max(1.5, r * 0.05), lineCap: .round))
        default:
            mouth.move(to: CGPoint(x: center.x - r * 0.14, y: mouthY - r * 0.03))
            mouth.addQuadCurve(
                to: CGPoint(x: center.x + r * 0.14, y: mouthY - r * 0.03),
                control: CGPoint(x: center.x, y: mouthY + r * 0.1)
            )
            gc.stroke(mouth, with: .color(.black.opacity(0.7)), style: StrokeStyle(lineWidth: max(1.5, r * 0.05), lineCap: .round))
        }
    }
}
