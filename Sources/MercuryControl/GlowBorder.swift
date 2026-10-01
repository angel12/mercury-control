import AppKit
import MercuryCore
import QuartzCore
import SwiftUI

/// Animated multi-colour glow around the screen edge. Built from Core Animation layers so the
/// rotation runs in the window server: redrawing blurred full-screen strokes from SwiftUI every
/// frame starved the main thread on a 4K display.
struct GlowBorder: NSViewRepresentable {
    let status: AssistantStatus

    func makeNSView(context: Context) -> GlowBorderView { GlowBorderView() }

    func updateNSView(_ view: GlowBorderView, context: Context) {
        view.colors = switch status {
        case .thinking: [.systemPurple, .systemIndigo, .systemBlue]
        case .acting: [.systemGreen, .systemMint, .systemTeal]
        default: [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemCyan]
        }
    }
}

final class GlowBorderView: NSView {
    /// Wide soft halo, medium glow, crisp edge line.
    private let bands: [(width: CGFloat, softness: CGFloat, opacity: Float)] = [(40, 26, 0.75), (12, 6, 1), (3, 0, 1)]
    private var gradients: [CAGradientLayer] = []
    private var masks: [CAShapeLayer] = []

    var colors: [NSColor] = [] {
        didSet {
            guard colors != oldValue else { return }
            // Repeat the first colour at the end so the conic gradient has no seam.
            let cg = (colors + colors.prefix(1)).map(\.cgColor)
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.4)
            gradients.forEach { $0.colors = cg }
            CATransaction.commit()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard let root = layer else { return }
        for band in bands {
            let container = CALayer()
            container.opacity = band.opacity

            let gradient = CAGradientLayer()
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = 2 * Double.pi
            spin.duration = 6
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            gradient.add(spin, forKey: "spin")

            // The mask's alpha (stroke plus its own shadow) shapes and softens the band.
            let mask = CAShapeLayer()
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineWidth = band.width
            mask.shadowColor = NSColor.black.cgColor
            mask.shadowOpacity = band.softness > 0 ? 1 : 0
            mask.shadowRadius = band.softness
            mask.shadowOffset = .zero

            container.addSublayer(gradient)
            container.mask = mask
            root.addSublayer(container)
            gradients.append(gradient)
            masks.append(mask)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A square covering the diagonal, so rotating it never exposes the corners.
        let side = hypot(bounds.width, bounds.height)
        let path = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
        for (gradient, mask) in zip(gradients, masks) {
            gradient.superlayer?.frame = bounds
            gradient.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            gradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
            mask.frame = bounds
            mask.path = path
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
