import MercuryCore
import SwiftUI

/// Full-screen, click-through overlay content: glowing edge border plus the mascot.
struct OverlayView: View {
    let model: AppModel
    /// Only the main display gets the mascot; every display gets the border.
    let showsMascot: Bool

    var body: some View {
        let status = model.status
        ZStack(alignment: .bottomTrailing) {
            // Only in the tree while visible, so the animation isn't running while idle.
            if status.showsBorder {
                GlowBorder(status: status)
                    .transition(.opacity)
            }

            if showsMascot && status.showsMascot {
                VStack(spacing: 4) {
                    MascotView(status: status)
                        .frame(width: 88, height: 88)
                    if status != .listening {
                        Text(status.title)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                    }
                }
                .padding(.trailing, 36)
                .padding(.bottom, 28)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: status)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

/// Animated multi-colour glow around the screen edge, like a "listening" aura.
struct GlowBorder: View {
    let status: AssistantStatus

    private var colors: [Color] {
        switch status {
        case .thinking: [.purple, .indigo, .blue, .purple]
        case .acting: [.green, .mint, .teal, .green]
        default: [.blue, .purple, .pink, .orange, .cyan, .blue]
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let angle = Angle.degrees(context.date.timeIntervalSinceReferenceDate * 60)
            let gradient = AngularGradient(colors: colors, center: .center, angle: angle)
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            ZStack {
                shape.strokeBorder(gradient, lineWidth: 18).blur(radius: 22).opacity(0.8)
                shape.strokeBorder(gradient, lineWidth: 6).blur(radius: 6)
                shape.strokeBorder(gradient, lineWidth: 2)
            }
        }
        .allowsHitTesting(false)
    }
}
