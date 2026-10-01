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
                VStack(alignment: .trailing, spacing: 6) {
                    if let feedback = model.feedback {
                        FeedbackBubble(feedback: feedback)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    VStack(spacing: 4) {
                        MascotView(status: status)
                            .frame(width: 88, height: 88)
                        if let caption {
                            Text(caption)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: Capsule())
                                .transition(.opacity)
                        }
                    }
                }
                .padding(.trailing, 36)
                .padding(.bottom, 28)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: status)
        .animation(.spring(duration: 0.35), value: model.feedback)
        // Pin to the corner: without the border, the stack is only as big as the mascot.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .ignoresSafeArea()
    }
}

extension OverlayView {
    private var caption: String? {
        if case .loading = model.engineState, !model.status.isMuted { return "Loading speech models…" }
        return model.status == .listening ? nil : model.status.title
    }
}

/// "What I heard → what I did", shown above the mascot for a couple of seconds.
private struct FeedbackBubble: View {
    let feedback: AppModel.Feedback

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("“\(feedback.heard)”")
                .font(.callout.weight(.medium))
                .lineLimit(2)
            Label(feedback.result, systemImage: feedback.succeeded ? "checkmark.circle.fill" : "questionmark.circle")
                .font(.caption)
                .foregroundStyle(feedback.succeeded ? .green : .secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 320, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }
}

