import CryptoKit
import Foundation
import Testing
@testable import MercuryControl

@MainActor struct HermesDesktopTests {
    @Test func routing() {
        #expect(HermesCommand.parse("List Hermes sessions.") == .list)
        #expect(HermesCommand.parse("Hermes, open Research") == .open("research"))
        #expect(HermesCommand.parse("Hermes status Research") == .status("research"))
        #expect(HermesCommand.parse("Read the latest reply from Research in Hermes") == .read("research"))
        #expect(HermesCommand.parse("Tell Hermes Research to Keep Case!") == .send("research", "Keep Case!"))
        #expect(HermesCommand.parse("Start a Hermes task to Compare A and B.") == .start("Compare A and B."))
        #expect(HermesCommand.parse("Stop the Research run in Hermes") == .stop)
        #expect(HermesCommand.parse("Hermes cancel") == .cancel)
        #expect(HermesCommand.parse("Tell Hermes, Research to run tests") == .send("research", "run tests"))
        #expect(HermesCommand.parse("Tell Hermes Research hello") == .invalid)
        #expect(HermesCommand.parse("Start a Hermes task, review tests") == .start("review tests"))
        #expect(HermesCommand.parse("Hermes start a task") == .invalid)
        #expect(HermesCommand.parse("Hermes start a task to") == .invalid)
        #expect(HermesCommand.parse("T3 open Research") == nil)
        #expect(HermesCommand.parse("Switch to Hermes") == nil)
        #expect(HermesCommand.parse("Hermes send Research hello") == .invalid)
    }

    @Test(arguments: [true, false]) func localPairing(valid: Bool) async throws {
        let desktop = HermesDesktop()
        desktop.start()
        defer { desktop.disconnect() }
        for _ in 0..<100 where desktop.code.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let parts = desktop.code.split(separator: "-")
        try #require(parts.count == 2)
        let key = SymmetricKey(data: Data(parts[1].utf8))
        let url = try #require(URL(string: "ws://127.0.0.1:\(parts[0])"))
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.resume()
        defer { socket.cancel() }
        func read() async throws -> String {
            guard case .string(let text) = try await socket.receive() else { throw URLError(.badServerResponse) }
            return text
        }
        let nonce = UUID().uuidString
        try await socket.send(.string(nonce))
        let challenge = try await read().split(separator: ":")
        try #require(challenge.count == 2)
        func proof(_ label: String) -> String {
            let data = Data("\(label):\(nonce):\(challenge[0])".utf8)
            return Data(HMAC<SHA256>.authenticationCode(for: data, using: key)).base64EncodedString()
        }
        #expect(challenge[1] == proof("mercury"))
        #expect(!desktop.paired)
        if !valid {
            try await socket.send(.string(proof("mercury")))
            do {
                _ = try await read()
                Issue.record("Invalid proof was accepted")
            } catch {
                #expect(desktop.active && !desktop.paired && !desktop.code.isEmpty)
            }
            return
        }
        try await socket.send(.string(proof("hermes")))
        let result = try await read()
        #expect(result == "paired")
        #expect(desktop.code.isEmpty)
        let earlier = ContinuousClock.now
        let id = UUID().uuidString.lowercased()
        try await socket.send(.string(#"{"machine":"remote-one","profile":"research","chats":[{"name":"Research","key":"\#(id)"}]}"#))
        for _ in 0..<100 where desktop.chats.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(desktop.chats.count == 1)
        let open = HermesCommand.open("research")
        #expect(!open.perform(on: desktop, spokenAt: earlier).succeeded)
        #expect(!HermesCommand.open("res").perform(on: desktop, spokenAt: .now).succeeded)
        #expect(open.perform(on: desktop, spokenAt: .now).succeeded)
        let received = try await read()
        #expect(received == id)
        #expect(!desktop.sendRequest(.send, desktop.chats.first, "should be denied"))
        try await socket.send(.string(#"{"machine":"other","profile":"research","chats":[]}"#))
        for _ in 0..<100 where desktop.paired { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!desktop.paired && desktop.chats.isEmpty)
        #expect(!open.perform(on: desktop, spokenAt: .now).succeeded)
    }
}
