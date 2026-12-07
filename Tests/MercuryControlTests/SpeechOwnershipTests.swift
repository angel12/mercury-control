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
    await engine.beginHold(first)
    await engine.process([1, 2])
    let repress = Task { await engine.beginHold(next) }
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
    for await event in engine.events {
        switch event {
        case .transcript(let text, _, _), .simulated(let text): commands.append(text)
        default: continue
        }
        if commands.last == "done" { break }
    }
    #expect(commands == ["12", "typed", "3", "done"])
}
