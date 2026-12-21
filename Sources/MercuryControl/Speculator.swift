import Foundation
import MercuryCore

/// Local preparation only. Nothing here can score a request, ask for approval,
/// or deliver input. A final command always supplies its own live AX handles.
@MainActor
final class Speculator {
    struct Prediction: Sendable {
        let text: String
        let snapshot: ScreenSnapshot
        let mode: S1Service.Mode
        let candidates: [Resolution]
        let request: Arbiter.Request?

        init(text: String, snapshot: ScreenSnapshot, mode: S1Service.Mode) {
            self.text = text
            self.snapshot = snapshot
            self.mode = mode
            candidates = ElementResolver.resolve(text, in: snapshot.elements, window: snapshot.windowFrame)
            if mode != .off, case .ambiguous(let contenders) = Arbiter.judge(candidates) {
                request = Arbiter.request(goal: text, app: snapshot.appName, contenders: contenders, screen: snapshot.elements)
            } else {
                request = nil
            }
        }

        func matches(_ final: String, live: ScreenSnapshot, mode: S1Service.Mode) -> Bool {
            text.utf8.elementsEqual(final.utf8) && self.mode == mode &&
                snapshot.matches(live, candidates: candidates)
        }
    }

    private(set) var utterance: UUID?
    private var prediction: Prediction?
    private(set) var preparation: Task<Void, Never>?
    private(set) var snapshot: Task<ScreenSnapshot?, Never>?
    private(set) var adoptions = 0
    private(set) var underPressure = false

    func discard() {
        utterance = nil
        prediction = nil
        preparation?.cancel()
        preparation = nil
        snapshot?.cancel()
        snapshot = nil
    }

    func pressure(_ value: Bool) {
        underPressure = value
        if value { discard() }
    }

    func begin(_ id: UUID, snapshot task: Task<ScreenSnapshot?, Never>) {
        discard()
        guard !underPressure else { task.cancel(); return }
        utterance = id
        snapshot = task
    }

    func prepare(_ text: String, id: UUID, mode: S1Service.Mode) {
        guard id == utterance, let snapshot, preparation == nil, !text.isEmpty,
              text.utf8.count <= 256, CommandParser.normalizedWords(text).count <= 14 else { return }
        preparation = Task(priority: .utility) { [weak self] in
            guard let screen = await snapshot.value, !Task.isCancelled else { return }
            let result = await Task.detached(priority: .utility) {
                Prediction(text: text, snapshot: screen, mode: mode)
            }.value
            guard !Task.isCancelled, self?.utterance == id else { return }
            self?.prediction = result
        }
    }

    /// Never wait for a speculative result on the final path.
    func consume(_ text: String, id: UUID, live: ScreenSnapshot, mode: S1Service.Mode) -> Prediction? {
        guard utterance == id else { return nil }
        defer { discard() }
        guard let prediction, prediction.matches(text, live: live, mode: mode) else { return nil }
        adoptions += 1
        return prediction
    }
}

extension ScreenSnapshot {
    /// An ID only has meaning in the window and candidate list that produced it.
    func matches(_ live: ScreenSnapshot, candidates: [Resolution]) -> Bool {
        guard let before = sourceWindow, let after = live.sourceWindow,
              CFEqual(before.element, after.element), appName == live.appName,
              windowFrame == live.windowFrame, elements == live.elements,
              navigationIDs == live.navigationIDs else { return false }
        return candidates.allSatisfy { candidate in
            let id = candidate.element.id
            guard let old = handles[id], let new = live.handles[id] else { return false }
            return CFEqual(old.element, new.element)
        }
    }
}
