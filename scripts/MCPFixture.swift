import Foundation
import MercuryMCPKit

// Stand in for the signed app and exercise the real stdio bridge with fake controls.
typealias Object = [String: Any]
let bridge = Process()
bridge.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
let input = Pipe(), output = Pipe()
bridge.standardInput = input
bridge.standardOutput = output
try bridge.run()
defer { if bridge.isRunning { bridge.terminate() } }

func call(_ method: String, _ params: Object = [:]) throws -> Object {
    let id = UUID().uuidString
    let request: Object = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data([10]))
    let reader = output.fileHandleForReading
    var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var line = Data()
    while line.last != 10 {
        guard line.count < MCPChannel.limit, poll(&event, 1, 7000) == 1 else {
            throw MCPChannel.Failure.invalid
        }
        let bytes = reader.availableData
        guard !bytes.isEmpty else { throw MCPChannel.Failure.disconnected }
        line.append(bytes)
    }
    guard let reply = try JSONSerialization.jsonObject(with: line) as? Object,
          reply["id"] as? String == id, let result = reply["result"] as? Object else { throw MCPChannel.Failure.invalid }
    return result
}

func observe() throws -> String {
    let result = try call("tools/call", ["name": "observe", "arguments": Object()])
    guard let text = (result["content"] as? [Object])?.first?["text"] as? String else {
        throw MCPChannel.Failure.invalid
    }
    return text
}

_ = try call("initialize", ["protocolVersion": "2025-11-25", "capabilities": Object(),
                            "clientInfo": ["name": "fixture", "version": "1"]])
try input.fileHandleForWriting.write(contentsOf: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8) + Data([10]))
let message = try observe()
guard let range = message.range(of: "[0-9A-F]{12}", options: .regularExpression) else {
    throw MCPChannel.Failure.invalid
}
let code = String(message[range])
if CommandLine.arguments.contains("--reject") {
    do {
        _ = try MCPChannel.connect(code: code)
        fatalError("Wrong signing identifier accepted")
    } catch MCPChannel.Failure.untrusted, MCPChannel.Failure.disconnected {
        try input.fileHandleForWriting.close()
        bridge.waitUntilExit()
        guard bridge.terminationStatus == 0 else { throw MCPChannel.Failure.invalid }
        print("Wrong signing identifier rejected.")
        exit(0)
    }
}
let socket = try MCPChannel.connect(code: code)
// Exercise multiple socket reads and stdio pipe fragments, including JSON escapes.
let fixture = MCPObservation(controls: (0..<64).map {
    .init(role: "AXButton", label: "Fixture \($0) " + String(repeating: "\"", count: 80))
}, truncated: true)
func awaitRequest(_ channel: MCPChannel, _ expected: MCPRequest = .observe) async throws {
    let limit = ContinuousClock.now + .seconds(3)
    var buffer = Data()
    while ContinuousClock.now < limit {
        if let request = try channel.request(buffer: &buffer) {
            guard request == expected else { throw MCPChannel.Failure.invalid }
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw MCPChannel.Failure.disconnected
}

let pending = Task.detached {
    try await awaitRequest(socket)
    try await socket.writeReply(.awaitingApproval)
}
guard try observe().contains("Waiting for local approval") else { throw MCPChannel.Failure.invalid }
try await pending.value
let respond = Task.detached {
    try await awaitRequest(socket)
    try await socket.writeReply(.observation(fixture))
}
let text = try observe()
try await respond.value
guard try JSONDecoder().decode(MCPObservation.self, from: Data(text.utf8)) == fixture else {
    throw MCPChannel.Failure.invalid
}
let requestID = UUID()
let keys = Task.detached {
    try await awaitRequest(socket, .execute(.tab))
    guard socket.quiet else { throw MCPChannel.Failure.invalid }
    try await socket.writeReply(.accepted(requestID))
    // A queued stop must inhibit posting before the app's next read.
    var event = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
    guard poll(&event, 1, 3000) == 1, !socket.quiet else { throw MCPChannel.Failure.invalid }
    try await awaitRequest(socket, .stop(requestID))
    try await socket.writeReply(.stopped(requestID))
    try await awaitRequest(socket, .status(requestID))
    try await socket.writeReply(.status(requestID, .stopped))
}
func checkReceipt(_ name: String, _ arguments: Object, _ status: String) throws {
    let result = try call("tools/call", ["name": name, "arguments": arguments])
    guard result["isError"] as? Bool == false,
          let text = (result["content"] as? [Object])?.first?["text"] as? String,
          let receipt = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
          receipt["status"] as? String == status, receipt["requestId"] as? String == requestID.uuidString
    else { throw MCPChannel.Failure.invalid }
}
try checkReceipt("execute", ["command": "press tab"], "pending")
try checkReceipt("stop", ["requestId": requestID.uuidString], "stopped")
try checkReceipt("status", ["requestId": requestID.uuidString], "stopped")
try await keys.value
socket.disconnect()
_ = try call("ping")
let next = try observe()
guard next.contains("pair a trusted client"), !next.contains(code),
      let newRange = next.range(of: "[0-9A-F]{12}", options: .regularExpression) else {
    throw MCPChannel.Failure.invalid
}
let replacement = try MCPChannel.connect(code: String(next[newRange]))
// Revocation in the middle of a fragmented response must never release partial content.
let revoke = Task.detached {
    try await awaitRequest(replacement)
    try replacement.write(Data(#"{"observation":{"_0":{"controls":[{"label":"PRIVATE"#.utf8))
    replacement.disconnect()
}
let denied = try observe()
try await revoke.value
guard denied.contains("Session unavailable"), !denied.contains("PRIVATE") else { throw MCPChannel.Failure.invalid }
let fresh = try observe()
guard let freshRange = fresh.range(of: "[0-9A-F]{12}", options: .regularExpression) else {
    throw MCPChannel.Failure.invalid
}
let slow = try MCPChannel.connect(code: String(fresh[freshRange]))
guard try observe().contains("timed out"), try observe().contains("pair a trusted client") else {
    throw MCPChannel.Failure.invalid
}
slow.disconnect()
try input.fileHandleForWriting.close()
bridge.waitUntilExit()
guard bridge.terminationStatus == 0 else { throw MCPChannel.Failure.disconnected }
print("Signed MCP pairing, observation, revocation and re-pairing checks passed.")
