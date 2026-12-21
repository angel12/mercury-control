import Foundation
import Testing
@testable import MercuryControl

@Suite struct InputBoundaryTests {
    @Test @MainActor func deniedMonitoringBlocksDeliveryWithoutOfferingResume() {
        let token = InputInterlock()
        do {
            _ = try token.installMonitors(trusted: false) {}
            Issue.record("Installed monitors without permission")
        } catch ActionExecutor.Failure.needsAccessibility {}
        catch { Issue.record("Unexpected setup failure") }
        #expect(token.stopped)
        do {
            try token.check()
            Issue.record("Input allowed without monitoring")
        } catch ActionExecutor.Failure.needsAccessibility {}
        catch { Issue.record("Permission denial treated as takeover") }
    }

    @Test(arguments: [true, false])
    func typingStopsBeforeNextChunk(_ takeover: Bool) {
        let token = InputInterlock()
        var output = ""
        let text = String(repeating: "a", count: 15) + "🌲" + "remaining"
        do {
            try ActionExecutor.sendChunks(text, token: token, focused: { takeover || output.isEmpty }) { units in
                output += String(decoding: units, as: UTF16.self)
                if takeover { token.interrupt() }
            }
            Issue.record("Input continued")
        } catch ActionExecutor.Failure.interrupted { #expect(takeover) }
        catch ActionExecutor.Failure.focusLost { #expect(!takeover) }
        catch { Issue.record("Unexpected error") }
        #expect(output == String(repeating: "a", count: 15))
    }

    @Test func addressesAreWebOnly() {
        #expect(ActionExecutor.webAddress("example.com/path")?.absoluteString == "https://example.com/path")
        for invalid in ["javascript:example.com", "file:///example.com", "user@site.com", "a b.com"] {
            #expect(ActionExecutor.webAddress(invalid) == nil)
        }
    }
}

extension InputBoundaryTests {
    @Test func exactInsertion() {
        #expect(KeyboardFocus.verifiedEdit(before: "draft ", selection: nil, inserted: "more", after: "draft more"))
        #expect(KeyboardFocus.verifiedEdit(before: "🌲 old", selection: NSRange(location: 3, length: 3),
                                            inserted: "new", after: "🌲 new"))
        #expect(!KeyboardFocus.verifiedEdit(before: "unchanged", selection: nil, inserted: "change", after: "unchanged"))
        #expect(!KeyboardFocus.verifiedEdit(before: nil, selection: nil, inserted: "hi", after: "hi"))
        #expect(!KeyboardFocus.verifiedEdit(before: "hi", selection: NSRange(location: 2, length: 10),
                                             inserted: "!", after: "hi!"))
    }
}
