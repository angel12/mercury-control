import AppKit
import Network

/// One authorization attempt, bound to an ephemeral IPv4 loopback port.
enum T3Browser {
    private enum Event: Sendable {
        case ready(URL)
        case callback(URL)
    }

    static func signIn(_ client: T3Client, endpoints: T3Discovery.Endpoints, operate: Bool = false,
                       open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws -> T3Grant {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "Mercury.T3Callback")
        let (events, sink) = AsyncThrowingStream<Event, Error>.makeStream()
        defer {
            listener.cancel()
            sink.finish()
        }
        let path = "/callback/" + UUID().uuidString
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                guard let port = listener?.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)")
                else { sink.finish(throwing: T3Error.authorization); return }
                sink.yield(.ready(url))
            case .failed: sink.finish(throwing: T3Error.authorization)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak listener] connection in
            guard let port = listener?.port else { connection.cancel(); return }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
            receive(connection, host: "127.0.0.1:\(port.rawValue)", path: path, data: Data()) {
                sink.yield(.callback($0))
            }
        }
        queue.asyncAfter(deadline: .now() + 180) { sink.finish(throwing: T3Error.authorization) }
        listener.start(queue: queue)
        var iterator = events.makeAsyncIterator()
        guard case .ready(let redirect) = try await iterator.next() else { throw CancellationError() }
        return try await client.authorize(endpoints, redirect: redirect, operate: operate) { url in
            try Task.checkCancellation()
            guard await open(url) else { throw T3Error.authorization }
            for try await event in events {
                if case .callback(let reply) = event { return reply }
            }
            throw CancellationError()
        }
    }

    private static func receive(_ connection: NWConnection, host: String, path: String, data: Data,
                                done: @escaping @Sendable (URL) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { chunk, _, complete, error in
            guard let chunk, data.count + chunk.count <= 16384, error == nil else {
                connection.cancel()
                return
            }
            let request = data + chunk
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel(); return }
                receive(connection, host: host, path: path, data: request, done: done)
                return
            }
            let lines = String(decoding: request[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count == 3, first[0] == "GET", first[1].hasPrefix(path + "?"),
                  lines.contains(where: { $0.lowercased() == "host: " + host }),
                  let url = URL(string: "http://" + host + first[1]) else {
                connection.cancel()
                return
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nReturn to Mercury Control to check sign-in."
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            done(url)
        }
    }
}
