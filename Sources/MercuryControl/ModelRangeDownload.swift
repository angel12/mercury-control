import Foundation

extension ModelInstaller {
    // Reuse connections across ranges without sharing cookies, cache or credentials.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    static func download(_ url: URL, _ range: Range<Int>, _ size: Int) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        let span = "\(range.lowerBound)-\(range.upperBound - 1)"
        request.setValue("bytes=\(span)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        let (stream, sink) = AsyncThrowingStream<Data, Error>.makeStream()
        task.delegate = RangeReceiver(header: "bytes \(span)/\(size)", limit: range.count, sink: sink)
        defer { task.cancel() }
        task.resume()
        var result = Data()
        for try await block in stream {
            try Task.checkCancellation()
            result.append(block)
        }
        try Task.checkCancellation()
        guard result.count == range.count else { throw Failure.invalidRange }
        return result
    }
}

// URLSession delivers callbacks serially on its delegate queue. Never start a temp-file
// download of an entire shard if a proxy ignores Range.
private final class RangeReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let header: String
    let sink: AsyncThrowingStream<Data, Error>.Continuation
    private var remaining: Int

    init(header: String, limit: Int, sink: AsyncThrowingStream<Data, Error>.Continuation) {
        self.header = header
        self.remaining = limit
        self.sink = sink
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            sink.finish(throwing: ModelInstaller.Failure.server(http.statusCode))
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range") == header,
              http.expectedContentLength == -1 || http.expectedContentLength == remaining,
              (http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity"
        else {
            sink.finish(throwing: ModelInstaller.Failure.invalidRange)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= remaining else {
            sink.finish(throwing: ModelInstaller.Failure.invalidRange)
            dataTask.cancel()
            return
        }
        remaining -= data.count
        sink.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        sink.finish(throwing: error)
    }
}
