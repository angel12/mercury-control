import MercuryCore
import SwiftUI

/// Full-screen, click-through overlay content: glowing edge border, plus the caption and speech
/// bubbles beside the mascot (which has its own panel, so it can be dragged and clicked).
struct OverlayView: View {
    let model: AppModel
    let mascot: MascotState
    /// This display's frame in Cocoa (bottom-left origin) coordinates.
    let screenFrame: CGRect
    /// This display in the same global point space as the target.
    let globalFrame: CGRect

    var body: some View {
        let status = model.status
        ZStack(alignment: .bottomTrailing) {
            // Only in the tree while visible, so the animation isn't running while idle.
            if status.showsBorder {
                GlowBorder(status: status)
                    .transition(.opacity)
            }

            if let rect = model.highlight.flatMap(localRect) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .frame(width: rect.width + 8, height: rect.height + 8)
                    .overlay {
                        if model.visualMarker {
                            Circle().fill(.white).frame(width: 5, height: 5)
                                .overlay(Circle().stroke(.black, lineWidth: 1.5))
                        }
                    }
                    .position(x: rect.midX, y: rect.midY)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }

            if model.visualMarker, let marker = model.highlight {
                // Only the display containing the center owns the prompt, even
                // when the highlight straddles a screen boundary.
                if globalFrame.contains(CGPoint(x: marker.midX, y: marker.midY)) {
                    let above = marker.midY >= globalFrame.midY
                    Group {
                        if let prompt = model.confirmationPrompt {
                            ConfirmBubble(prompt: prompt)
                        } else if let feedback = model.feedback {
                            FeedbackBubble(feedback: feedback)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 40)
                    .frame(maxHeight: max(0, screenFrame.height / 2 - 24))
                    .clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: above ? .top : .bottom)
                }
            } else if let review = model.calendarDraft {
                VStack(spacing: 5) {
                    if review.draft.paused {
                        Text("Calendar draft paused").font(.headline)
                        Text("Say “Mercury, resume task”. The 90-second timer is still running.")
                    } else if let editor = review.destination {
                        Text("Check \(editor.rawValue)").font(.headline)
                        if review.canSearchInvitees {
                            Text("Focus the empty guest field and say “Mercury, fill invitee”.")
                        }
                    } else if review.openingCalendar {
                        Text("Opening Apple Calendar…").font(.headline)
                    } else if review.draft.start == nil {
                        Text("What time is lunch?").font(.headline)
                        Text("Say “Mercury, set time to noon” or “Mercury, set time to one PM”.")
                    } else {
                        Text("Calendar draft ready").font(.headline)
                        Text("Mercury menu → Review Calendar draft… to add or export within 90 seconds.")
                    }
                    if !review.draft.paused, let status = review.inviteeStatus {
                        Text(status).font(.caption)
                    }
                    Text(review.destination != nil ? "“Mercury, stop task” ends assistance without undoing an import." :
                         review.draft.paused ? "Say “Mercury, stop task” to discard." :
                         "Say “Mercury, pause task” to pause or “Mercury, stop task” to discard.").font(.caption)
                }
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else if let navigation = model.calendarNavigation {
                VStack {
                    Text("\(navigation.mode.rawValue) view · \(navigation.progress)").font(.headline)
                    if !navigation.sendingToday {
                        let alternative = navigation.mode == .week ? "day" : "week"
                        Text("Say “Mercury, change to \(alternative) view”.").font(.caption)
                    }
                    Text(navigation.paused ? "Say “Mercury, resume task” or “Mercury, stop task”." :
                        "Say “Mercury, pause task” or “Mercury, stop task”.").font(.caption)
                }
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else if let task = model.voiceSimulation {
                VStack(spacing: 5) {
                    Text("Calendar simulation · Step \(task.session.steps) of \(AgentSession.stepLimit)").font(.headline)
                    Text(task.voicePrompt)
                    Text(model.listeningMode == .alwaysOn ? "Start replies with “Mercury”. Say “Mercury, stop task” to exit." : "Hold to reply. Say “stop task” to exit.")
                        .font(.caption)
                }
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else if model.followUpSeconds != nil {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    if let seconds = model.followUpSeconds {
                        Label("Follow-ups · \(seconds)s", systemImage: "mic.fill")
                            .font(.callout.weight(.medium)).monospacedDigit()
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                    }
                }
                .padding(.bottom, 30)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            if !model.visualMarker, let rect = mascotRect, mascot.isVisible(for: status) {
                MascotCallout(model: model, caption: caption, mascot: rect, screen: screenFrame.size)
            }
        }
        .animation(.spring(duration: 0.35), value: status)
        .animation(.spring(duration: 0.35), value: model.feedback)
        .animation(.spring(duration: 0.35), value: model.confirmationPrompt)
        .animation(.easeOut(duration: 0.15), value: model.highlight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        // Never animate a previous callout or marker across the new target.
        .transaction { if model.visualMarker { $0.disablesAnimations = true; $0.animation = nil } }
        .ignoresSafeArea()
    }
}

extension OverlayView {
    /// Converts a global top-left-origin rect into this display's SwiftUI coordinates, or nil
    /// if it's on another display.
    private func localRect(_ global: CGRect) -> CGRect? {
        guard globalFrame.intersects(global) else { return nil }
        return global.offsetBy(dx: -globalFrame.minX, dy: -globalFrame.minY)
    }

    /// The mascot's frame in this display's SwiftUI coordinates, or nil if it's on another display.
    private var mascotRect: CGRect? {
        let frame = mascot.frame
        guard screenFrame.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
        return CGRect(x: frame.minX - screenFrame.minX, y: screenFrame.maxY - frame.maxY,
                      width: frame.width, height: frame.height)
    }

    private var caption: String? {
        if case .loading = model.engineState, !model.status.isMuted { return "Loading speech models…" }
        if model.dictating && model.status == .listening { return "Typing — say “stop typing”" }
        return model.status == .listening ? nil : model.status.title
    }
}

/// Caption and bubbles hung off the mascot: above it in the lower half of the screen, below it
/// in the upper half, lined up with whichever side of it faces the middle of the screen.
private struct MascotCallout: View {
    let model: AppModel
    let caption: String?
    /// The mascot in this display's SwiftUI (top-left origin) coordinates.
    let mascot: CGRect
    let screen: CGSize

    private let gap: CGFloat = 6

    var body: some View {
        let above = mascot.midY > screen.height / 2
        let trailing = mascot.midX > screen.width / 2
        VStack(alignment: trailing ? .trailing : .leading, spacing: gap) {
            if above {
                bubble(edge: .bottom)
                captionView
            } else {
                captionView
                bubble(edge: .top)
            }
        }
        .padding(EdgeInsets(top: above ? 0 : mascot.maxY + gap,
                            leading: trailing ? 0 : mascot.minX,
                            bottom: above ? screen.height - mascot.minY + gap : 0,
                            trailing: trailing ? screen.width - mascot.maxX : 0))
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: Alignment(horizontal: trailing ? .trailing : .leading, vertical: above ? .bottom : .top))
    }

    @ViewBuilder private func bubble(edge: Edge) -> some View {
        if let prompt = model.confirmationPrompt {
            ConfirmBubble(prompt: prompt)
                .transition(.move(edge: edge).combined(with: .opacity))
        } else if let feedback = model.feedback {
            FeedbackBubble(feedback: feedback)
                .transition(.move(edge: edge).combined(with: .opacity))
        }
    }

    @ViewBuilder private var captionView: some View {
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

/// "What I heard → what I did", shown beside the mascot for a couple of seconds.
private struct FeedbackBubble: View {
    let feedback: AppModel.Feedback

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !feedback.heard.isEmpty {
                Text("“\(feedback.heard)”")
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
            }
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


/// "Click “Delete”? Say yes or no": stays up until answered or timed out.
private struct ConfirmBubble: View {
    let prompt: String

    var body: some View {
        Label {
            Text(prompt)
        } icon: {
            Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
        }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 320, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.orange, lineWidth: 2))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }
}
