import Foundation

@main struct HermesFixture {
    @MainActor static func main() async throws {
        let desktop = HermesDesktop { text in
            guard text == "reply-reviewed" else { exit(6) }
            FileHandle.standardOutput.write(Data("playback-ready\n".utf8))
        }
        desktop.permitted = { true }
        desktop.start()
        for _ in 0..<100 where desktop.code.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        guard !desktop.code.isEmpty else { exit(1) }
        FileHandle.standardOutput.write(Data((desktop.code + "\n").utf8))
        for try await line in FileHandle.standardInput.bytes.lines {
            if line == "read" {
                guard desktop.chats.first?.progress == .completed,
                      desktop.sendRequest(.read, desktop.chats.first, nil) else { exit(7) }
                continue
            }
            if line == "start" {
                guard desktop.sendRequest(.start, nil, "new-task") else { exit(5) }
                continue
            }
            if line == "send" || line == "decline" {
                for _ in 0..<50 where desktop.chats.first?.progress != .completed {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard desktop.chats.first?.progress == .completed,
                      desktop.sendRequest(.send, desktop.chats.first, line == "send" ? "reviewed" : "declined") else { exit(4) }
                continue
            }
            for _ in 0..<50 where desktop.chats.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            guard line == "open", desktop.paired, desktop.chats.count == 1,
                  let chat = desktop.chats.first, chat.name == "Research" else { exit(2) }
            desktop.open(chat)
            for _ in 0..<200 where desktop.paired && !desktop.chats.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard desktop.paired, desktop.chats.isEmpty else { exit(3) }
            FileHandle.standardOutput.write(Data("removed\n".utf8))
        }
        desktop.disconnect()
    }
}
