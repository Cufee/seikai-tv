import Foundation

/// One seekable file. Only mpv's demux thread waits; URLSession, stop and replacement
/// loads wake it via the condition. All mutable state below is under that condition.
final class MediaRangeReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure { case interrupted, unauthorized }

    private let condition = NSCondition()
    private let session: URLSession
    private let request: URLRequest
    private let onFailure: @MainActor @Sendable (MediaRangeReader) -> Void
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var failureReason: Failure?
    private var length: Int64 = 0
    private var etag: String?
    private var offset: Int64 = 0
    private var end: Int64 = 0 // exclusive end of the current bounded request
    private var buffer = Data()
    private var attempts = 0

    init?(url: URL, headers: [String: String], configuration: URLSessionConfiguration = .ephemeral,
          onFailure: @escaping @MainActor @Sendable (MediaRangeReader) -> Void) {
        // The caller resolves the opaque URL against its trusted origin. Never give
        // credentials to file handlers, cleartext remote hosts or ambient sessions.
        guard let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.scheme?.lowercased() == "https" ||
                (url.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
              headers.keys.filter({ $0.lowercased() == "authorization" }).count == 1,
              headers.allSatisfy({ !$0.key.contains(where: \.isWhitespace) && !$0.value.contains(where: \.isNewline) })
        else { return nil }

        var request = URLRequest(url: url.absoluteURL)
        request.allHTTPHeaderFields = headers
        guard let auth = request.value(forHTTPHeaderField: "Authorization"),
              auth.lowercased().hasPrefix("bearer "), auth.count > 7 else { return nil }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(nil, forHTTPHeaderField: "Range")
        request.setValue(nil, forHTTPHeaderField: "If-Range")
        self.request = request
        self.onFailure = onFailure
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    var failure: Failure? { condition.withLock { failureReason } }
    private var failed: Bool { failureReason != nil }

    func cancel() {
        condition.withLock {
            cancelled = true
            task = nil
            condition.broadcast()
        }
        session.invalidateAndCancel()
    }

    func size() -> Int64 {
        condition.withLock {
            while !cancelled && !failed && length == 0 {
                if task == nil { startRequest() }
                if !failed { condition.wait() }
            }
            return cancelled || failed ? -1 : length
        }
    }

    func seek(to position: Int64) -> Int64 {
        condition.withLock {
            guard !cancelled, !failed, position >= 0, length == 0 || position <= length else { return -1 }
            if position != offset {
                task?.cancel()
                task = nil
                buffer.removeAll()
                offset = position
                end = position
                attempts = 0
            }
            return position
        }
    }

    func read(into destination: UnsafeMutableRawBufferPointer) -> Int64 {
        guard size() > 0 else { return -1 }
        return condition.withLock {
            while !cancelled && !failed {
                if offset >= length { return 0 }
                if !buffer.isEmpty {
                    let count = buffer.copyBytes(to: destination)
                    buffer.removeFirst(count)
                    offset += Int64(count)
                    return Int64(count)
                }
                if task == nil {
                    if offset == end {
                        end = offset + min(length - offset, 1024 * 1024)
                        attempts = 0
                    }
                    startRequest()
                }
                if !failed { condition.wait() }
            }
            return -1
        }
    }

    // A dropped task leaves the validated prefix in the buffer. Once consumed,
    // offset is exactly the first byte still missing, even after a short read.
    private func startRequest() {
        guard attempts < 3 else { fail(); return }
        attempts += 1
        var next = request
        if let etag {
            next.setValue("bytes=\(offset)-\(end - 1)", forHTTPHeaderField: "Range")
            next.setValue(etag, forHTTPHeaderField: "If-Range")
        } else {
            next.httpMethod = "HEAD"
        }
        let task = session.dataTask(with: next)
        task.delegate = self
        self.task = task
        task.resume()
    }

    private func fail(_ reason: Failure = .interrupted) {
        failureReason = reason
        condition.broadcast()
        Task { @MainActor in onFailure(self) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        condition.withLock {
            if self.task === task, !failed { fail() }
        }
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let disposition: URLSession.ResponseDisposition = condition.withLock {
            guard task === dataTask, !failed, let http = response as? HTTPURLResponse else { return .cancel }
            if (500...599).contains(http.statusCode) { return .cancel } // bounded retry
            guard validResponse(http) else {
                // In particular, If-Range mismatch returns 200 and potentially the
                // entire replacement file. Reject it before accepting any body.
                fail(http.statusCode == 401 ? .unauthorized : .interrupted)
                return .cancel
            }
            return .allow
        }
        completionHandler(disposition)
    }

    private func validResponse(_ response: HTTPURLResponse) -> Bool {
        guard response.url == request.url,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let tag = response.value(forHTTPHeaderField: "ETag"),
              let count = Int64(response.value(forHTTPHeaderField: "Content-Length") ?? ""), count > 0
        else { return false }
        if let etag {
            return response.statusCode == 206 && tag == etag && count == end - offset &&
                response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(end - 1)/\(length)"
        }
        guard response.statusCode == 200, tag.count >= 2, tag.first == "\"", tag.last == "\"",
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) })
        else { return false }
        etag = tag
        length = count
        return true
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.withLock {
            guard task === dataTask, !failed else { return }
            guard data.count <= end - offset - Int64(buffer.count) else { fail(); return }
            buffer.append(data)
            condition.broadcast()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.withLock {
            guard self.task === task else { return }
            self.task = nil
            condition.broadcast()
        }
    }
}
