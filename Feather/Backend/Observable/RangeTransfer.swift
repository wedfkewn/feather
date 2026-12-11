import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Requests may carry source-specific credentials. Never forward arbitrary source
/// headers across origins, even on a later hop back to the original host.
enum DownloadRequests {
    static func redirected(_ task: URLSessionTask, response: HTTPURLResponse, proposed: URLRequest) -> URLRequest? {
        guard let url = proposed.url, let source = response.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return nil }
        func port(_ u: URL) -> Int? { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        func sameOrigin(_ lhs: URL?, _ rhs: URL) -> Bool {
            guard let lhs else { return false }
            return lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
                && lhs.host?.lowercased() == rhs.host?.lowercased() && port(lhs) == port(rhs)
        }
        let same = sameOrigin(source, url)
        let previous = task.currentRequest ?? task.originalRequest
        let keepHeaders = same && sameOrigin(previous?.url, source)
        var next = URLRequest(url: url)
        next.httpMethod = previous?.httpMethod ?? proposed.httpMethod
        next.httpShouldHandleCookies = same && (previous?.httpShouldHandleCookies ?? true)
        let safe = ["user-agent", "accept", "accept-encoding", "range", "if-range"]
        for (key, value) in previous?.allHTTPHeaderFields ?? [:] {
            if keepHeaders || safe.contains(key.lowercased()) {
                next.setValue(value, forHTTPHeaderField: key)
            }
        }
        return next
    }

    static func clean(_ request: URLRequest) -> URLRequest {
        var result = request
        for key in ["Range", "If-Range"] { result.setValue(nil, forHTTPHeaderField: key) }
        return result
    }
}

/// URLSession delivers response and data callbacks on its serial delegate queue.
/// A rejected range is cancelled as soon as its HTTP headers arrive.
private final class RangeConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Reply {
        let response: HTTPURLResponse
        let data: Data
    }

    private final class Pending {
        let limit: Int
        let head: Bool
        let continuation: CheckedContinuation<Reply, Error>
        var response: HTTPURLResponse?
        var data = Data()
        init(_ limit: Int, head: Bool, continuation: CheckedContinuation<Reply, Error>) {
            self.limit = limit
            self.head = head
            self.continuation = continuation
        }
    }

    private let queue = OperationQueue()
    private var pending = [Int: Pending]()
    private var session: URLSession!

    init(configuration: URLSessionConfiguration) {
        super.init()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func close() { session.invalidateAndCancel() }

    func read(_ request: URLRequest, limit: Int) async throws -> Reply {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    // Install before resume. Cancellation may have raced registration.
                    guard task.state != .canceling && task.state != .completed else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.pending[task.taskIdentifier] = Pending(limit, head: request.httpMethod == "HEAD",
                                                               continuation: continuation)
                    task.resume()
                }
            }
        }, onCancel: {
            self.queue.addOperation { task.cancel() }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(DownloadRequests.redirected(task, response: response, proposed: request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        if let http = response as? HTTPURLResponse, [408, 429, 500, 502, 503, 504].contains(http.statusCode) {
            pending.removeValue(forKey: id)?.continuation.resume(throwing: URLError(.resourceUnavailable))
            completionHandler(.cancel)
            return
        }
        guard let item = pending[id], let http = response as? HTTPURLResponse,
              item.head || (http.statusCode == 206 && (http.expectedContentLength < 0 || http.expectedContentLength <= Int64(item.limit)))
        else {
            pending.removeValue(forKey: id)?.continuation.resume(throwing: TransferIssue.inconsistent)
            completionHandler(.cancel)
            return
        }
        item.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        guard let item = pending[id] else { return }
        guard data.count <= item.limit - item.data.count else {
            pending.removeValue(forKey: id)?.continuation.resume(throwing: TransferIssue.inconsistent)
            dataTask.cancel()
            return
        }
        item.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let item = pending.removeValue(forKey: task.taskIdentifier) else { return }
        if let error { item.continuation.resume(throwing: error) }
        else if let http = item.response { item.continuation.resume(returning: Reply(response: http, data: item.data)) }
        else { item.continuation.resume(throwing: TransferIssue.incomplete) }
    }
}

private enum TransferIssue: Error { case inconsistent, incomplete }

private actor RangeFile {
    private let handle: FileHandle
    private(set) var written: Int64 = 0

    init(url: URL, size: Int64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
    }

    func write(_ data: Data, at position: Int64) throws -> Int64 {
        try handle.seek(toOffset: UInt64(position))
        try handle.write(contentsOf: data)
        written += Int64(data.count)
        return written
    }

    func finish(expected: Int64) throws {
        guard written == expected else { throw TransferIssue.incomplete }
        try handle.synchronize()
        try handle.close()
    }
}

private final class TransferPause: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ paused: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = paused
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

actor RangeTransfer {
    private let pauseState = TransferPause()
    nonisolated func pause(_ value: Bool) { pauseState.set(value) }

    private func checkpoint() async throws {
        while pauseState.get() { try await Task.sleep(nanoseconds: 100_000_000) }
        try Task.checkCancellation()
    }

    private struct Resource {
        let url: URL
        let size: Int64
        let tag: String
        let field: String
        let filename: String?
    }

    private func ranged(_ base: URLRequest, _ first: Int64, _ last: Int64, tag: String? = nil) -> URLRequest {
        var request = base
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(first)-\(last)", forHTTPHeaderField: "Range")
        request.setValue(tag, forHTTPHeaderField: "If-Range")
        return request
    }

    private func validator(_ http: HTTPURLResponse) -> (String, String)? {
        if let tag = http.value(forHTTPHeaderField: "ETag") {
            guard tag.count >= 2, tag.first == "\"", tag.last == "\"",
                  tag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) || $0 >= 128 })
            else { return nil }
            return ("ETag", tag)
        }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let modified = http.value(forHTTPHeaderField: "Last-Modified"),
              let date = http.value(forHTTPHeaderField: "Date"),
              let modification = parser.date(from: modified), let received = parser.date(from: date),
              received.timeIntervalSince(modification) >= 60 else { return nil }
        return ("Last-Modified", modified)
    }

    private func probe(_ base: URLRequest, session: RangeConnection) async throws -> Resource {
        var head = base
        head.httpMethod = "HEAD"
        head.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let hint = try? await session.read(head, limit: 0)
        try await checkpoint()
        let reply = try await session.read(ranged(base, 0, 0), limit: 1)
        let http = reply.response
        guard reply.data.count == 1, http.statusCode == 206, let url = http.url,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let size = Int64(range.split(separator: "/").last ?? ""), size > 1,
              range == "bytes 0-0/\(size)", identity(http),
              http.expectedContentLength < 0 || http.expectedContentLength == 1,
              let (field, tag) = validator(http) else { throw TransferIssue.inconsistent }
        if let h = hint?.response, h.statusCode == 200, h.url == url {
            if let t = h.value(forHTTPHeaderField: field), t != tag { throw TransferIssue.inconsistent }
            if identity(h), h.expectedContentLength >= 0, h.expectedContentLength != size { throw TransferIssue.inconsistent }
        }
        return Resource(url: url, size: size, tag: tag, field: field, filename: http.suggestedFilename)
    }

    private func identity(_ response: HTTPURLResponse) -> Bool {
        (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    }

    /// Each lane commits disjoint consecutive offsets. A retry starts at its
    /// first unwritten byte and still requires the original strong validator.
    private func lane(_ base: URLRequest, resource: Resource, low: Int64, high: Int64,
                      session: RangeConnection, file: RangeFile, progress: @escaping (Int64, Int64) -> Void) async throws {
        var offset = low
        var failures = 0
        while offset <= high {
            try await checkpoint()
            do {
                let length = min(512 * 1024, high - offset + 1)
                let end = offset + (length - 1)
                let reply = try await session.read(ranged(base, offset, end, tag: resource.tag), limit: Int(length))
                let http = reply.response
                guard http.statusCode == 206, http.url == resource.url, identity(http),
                      http.value(forHTTPHeaderField: resource.field) == resource.tag,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(end)/\(resource.size)",
                      http.expectedContentLength < 0 || http.expectedContentLength == length
                else { throw TransferIssue.inconsistent }
                guard reply.data.count == Int(length) else { throw TransferIssue.incomplete }
                try await checkpoint()
                let count = try await file.write(reply.data, at: offset)
                offset += length
                progress(count, resource.size)
            } catch TransferIssue.inconsistent { throw TransferIssue.inconsistent }
            catch {
                try Task.checkCancellation()
                failures += 1
                guard failures <= 2 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(failures) * 200_000_000)
            }
        }
    }

    func run(_ request: URLRequest, directory: URL, count: Int,
             progress: @escaping (Int64, Int64) -> Void) async throws -> URL {
        let config = URLSessionConfiguration.default
        let lanes = min(16, max(1, count))
        config.httpMaximumConnectionsPerHost = lanes
        config.urlCache = nil
        let session = RangeConnection(configuration: config)
        defer { session.close() }
        let base = DownloadRequests.clean(request)
        let resource = try await probe(base, session: session)
        let part = directory.appendingPathComponent("transfer.part")
        defer { try? FileManager.default.removeItem(at: part) }
        let file = try RangeFile(url: part, size: resource.size)
        let n = min(resource.size, Int64(lanes))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var low: Int64 = 0
            for i in 0..<n {
                let start = low
                low += resource.size / n + (i < resource.size % n ? 1 : 0)
                let end = low - 1
                group.addTask {
                    try await self.lane(base, resource: resource, low: start, high: end,
                                        session: session, file: file, progress: progress)
                }
            }
            while try await group.next() != nil { }
        }
        try Task.checkCancellation()
        try await file.finish(expected: resource.size)
        let name = resource.filename ?? request.url?.lastPathComponent ?? ""
        let result = directory.appendingPathComponent(name.lowercased().hasSuffix(".tipa") ? "package.tipa" : "package.ipa")
        try FileManager.default.moveItem(at: part, to: result)
        return result
    }
}
