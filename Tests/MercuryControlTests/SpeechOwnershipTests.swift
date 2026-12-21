import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@Test func lateTranscriptDuringAndAfterMute() {
    var session = ListeningSession()
    let ended = Date()
    session.changedMute(to: true, at: ended.addingTimeInterval(1))
    #expect(!session.accepts(endedAt: ended))
    session.changedMute(to: false, at: ended.addingTimeInterval(2))
    #expect(!session.accepts(endedAt: ended))
    #expect(session.accepts(endedAt: ended.addingTimeInterval(3)))
}

@Test func fastRepressPreservesBothHoldsAndOrdersSimulatedSpeech() async {
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (resume, gate) = AsyncStream<Void>.makeStream()
    let engine = SpeechEngine { samples in
        if samples.first == 1 {
            signal.finish()
            for await _ in resume {}
        }
        return samples.map { String(Int($0)) }.joined()
    }
    await engine.setHoldMode(true)
    let first = UUID(), next = UUID()
    let began = ContinuousClock.now - .seconds(2)
    await engine.beginHold(first, at: began)
    await engine.process([1, 2])
    let repress = Task { await engine.beginHold(next, at: began + .seconds(1)) }
    for await _ in started {}
    await engine.enqueueSimulation("typed")
    gate.finish()
    await repress.value
    await engine.endHold(first)
    await engine.process([3])
    await engine.reset(stoppedHold: first)
    await engine.endHold(next)
    // A final marker makes missing transcripts fail the assertion without hanging.
    await engine.enqueueSimulation("done")
    var commands: [String] = []
    var ids = Set<UUID>()
    var starts: [ContinuousClock.Instant] = []
    for await event in engine.events {
        switch event {
        case .transcript(let text, _, _, let id, let start, _):
            starts.append(start)
            ids.insert(id)
            commands.append(text)
        case .simulated(let text): commands.append(text)
        default: continue
        }
        if commands.last == "done" { break }
    }
    #expect(ids == [first, next])
    #expect(starts == [began, began + .seconds(1)])
    #expect(commands == ["12", "typed", "3", "done"])
}

@Test func speakerVerdictBelongsToTheRecognizedAudio() async throws {
    let engine = SpeechEngine { _ in "new tab" }
    await engine.setSpeakerCheck { samples, id, text in
        guard samples == [4, 2], text == "new tab" else { return .unknown }
        return .match(utterance: id)
    }
    await engine.setHoldMode(true)
    let hold = UUID()
    await engine.beginHold(hold)
    await engine.process([4, 2])
    await engine.endHold(hold)
    await engine.enqueueSimulation("end")
    for await event in engine.events {
        switch event {
        case .transcript(_, _, _, let id, _, let verdict):
            #expect(verdict == .match(utterance: id))
            return
        case .simulated: Issue.record("Missing recognition result"); return
        default: continue
        }
    }
}

@Test func stoppedTapCannotFeedTheNextHold() async {
    let engine = SpeechEngine { samples in
        #expect(samples == [3])
        return "new"
    }
    await engine.setHoldMode(true)
    let cutoff = ContinuousClock.now
    let old = cutoff - .milliseconds(250)
    await engine.reset(stoppedHold: UUID(), cutoff: cutoff)
    await engine.process([1], capturedAt: old) // queued before the new hold
    let hold = UUID()
    await engine.beginHold(hold)
    await engine.process([2], capturedAt: old) // queued during the new hold
    await engine.process([3], capturedAt: cutoff)
    await engine.endHold(hold)
    await engine.enqueueSimulation("end")
    for await event in engine.events {
        switch event {
        case .transcript(let text, _, _, _, _, _): #expect(text == "new"); return
        case .simulated: Issue.record("New audio dropped"); return
        default: continue
        }
    }
}
