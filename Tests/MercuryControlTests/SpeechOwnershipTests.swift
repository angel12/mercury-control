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
    let engine = SpeechEngine { samples in samples.map { String(Int($0)) }.joined() }
    await engine.setHoldMode(true)
    let first = UUID(), next = UUID()
    await engine.beginHold(first)
    await engine.process([1, 2])
    await engine.beginHold(next)
    engine.enqueueSimulation("typed")
    await engine.endHold(first)
    await engine.process([3])
    await engine.endHold(next)
    // A final marker makes missing transcripts fail the assertion without hanging.
    engine.enqueueSimulation("done")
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
