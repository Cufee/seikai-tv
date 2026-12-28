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
    private static let probe: Int64 = 1 << 20
    private var nextRange = probe
    private let growsRanges: Bool
    private var retryBase: Int64 = 0
    private var buffer = Data()
    private var cursor = 0
    // A demuxer can briefly jump to a tail index then return to the previous
    // read. Keep one independent, validated window for this reader only.
    private var previous: (start: Int64, bytes: Data)?
    private var acceptingBody = false
    private var attempts = 0
    private var transferred: UInt64 = 0

    /// - Parameter growsRanges: Off for reading short pieces, which would mostly discard a grown range.
    init?(url: URL, headers: [String: String], length: Int64? = nil, etag: String? = nil, growsRanges: Bool = true,
          configuration: URLSessionConfiguration = .ephemeral,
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
        self.growsRanges = growsRanges
        // The authenticated start response pins the very same representation
        // as HEAD. Each GET still requires an exact ETag and Content-Range.
        if let length, length > 0, let etag, Self.strongTag(etag) {
            self.length = length
            self.etag = etag
        }
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    var failure: Failure? { condition.withLock { failureReason } }
    var receivedBytes: UInt64 { condition.withLock { transferred } }
    private var failed: Bool { failureReason != nil }

    func cancel() {
        condition.withLock {
            cancelled = true
            previous = nil
            buffer = Data()
            cursor = 0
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
            guard position != offset else { return position }
            let start = offset - Int64(cursor)
            if position >= start, position - start < Int64(buffer.count) {
                cursor = Int(position - start)
                offset = position
                return position
            }
            task?.cancel()
            task = nil
            let saved = previous
            if !buffer.isEmpty {
                // Copy a bounded region around the cursor without retaining
                // the backing allocation of a larger sequential download.
                let window = min(buffer.count, Int(Self.probe))
                let lower = min(buffer.count - window, max(0, cursor - window / 2))
                let upper = lower + window
                previous = (start + Int64(lower), buffer.subdata(in: lower..<upper))
            }
            offset = position
            if let saved, position >= saved.start, position - saved.start < Int64(saved.bytes.count) {
                buffer = saved.bytes
                cursor = Int(position - saved.start)
                end = saved.start + Int64(buffer.count)
            } else {
                buffer = Data()
                cursor = 0
                end = position
            }
            nextRange = Self.probe
            attempts = 0
            return position
        }
    }

    func read(into destination: UnsafeMutableRawBufferPointer) -> Int64 {
        guard size() > 0 else { return -1 }
        return condition.withLock {
            while !cancelled && !failed {
                if offset >= length { return 0 }
                if cursor < buffer.count {
                    let count = buffer.copyBytes(to: destination, from: cursor..<buffer.count)
                    cursor += count
                    offset += Int64(count)
                    return Int64(count)
                }
                if task == nil {
                    if offset == end {
                        // Keep header and seek probes small. Grow only when mpv consumes
                        // a whole range, with one request and at most 4 MiB outstanding.
                        end = offset + min(length - offset, nextRange)
                        if growsRanges { nextRange = min(nextRange * 2, 4 * Self.probe) }
                        retryBase = offset
                        attempts = 0
                    } else if offset - retryBase >= Self.probe {
                        // Count the attempted prefix in the current MiB. A loss after
                        // genuine progress must not exhaust the next MiB's retries.
                        let prefix = (offset - retryBase) % Self.probe
                        retryBase = offset - prefix
                        attempts = prefix == 0 ? 0 : 1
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
        buffer = Data()
        cursor = 0
        acceptingBody = false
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
            acceptingBody = http.statusCode == 206
            return .allow
        }
        completionHandler(disposition)
    }

    private static func strongTag(_ tag: String) -> Bool {
        tag.count >= 2 && tag.utf8.count <= 256 && tag.first == "\"" && tag.last == "\"" &&
            tag.utf8.dropFirst().dropLast().allSatisfy { $0 == 33 || (35...126).contains($0) }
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
        guard response.statusCode == 200, Self.strongTag(tag) else { return false }
        etag = tag
        length = count
        return true
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.withLock {
            guard task === dataTask, !failed, acceptingBody else { return }
            guard data.count <= end - offset - Int64(buffer.count - cursor) else { fail(); return }
            buffer.append(data)
            transferred &+= UInt64(data.count)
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
