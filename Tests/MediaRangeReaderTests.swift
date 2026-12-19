import Foundation
import XCTest
@testable import Seikai

final class MediaRangeReaderTests: XCTestCase {
    private func reader(_ scenario: String, length: Int64? = nil, etag: String? = nil) throws -> MediaRangeReader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaProtocol.self]
        return try XCTUnwrap(MediaRangeReader(
            url: URL(string: "https://media.invalid/\(scenario)?opaque=abc%2Fdef")!,
            headers: ["Authorization": "Bearer fixture", "X-Extra": "supplied"],
            length: length, etag: etag,
            configuration: config, onFailure: { _ in }
        ))
    }

    func testIndexRoundTripReusesValidatedRangesOnlyWithinOneReader() throws {
        let unit = 1 << 20
        let size = 8 * unit
        let reader = try reader("pinnedCache", length: Int64(size), etag: "\"original\"")
        defer { reader.cancel() }
        func check(_ position: Int, _ count: Int, transferred: Int) throws {
            XCTAssertEqual(reader.seek(to: Int64(position)), Int64(position))
            var bytes = [UInt8](repeating: 0, count: 4096)
            var offset = position
            while offset < position + count {
                let length = bytes.withUnsafeMutableBytes { reader.read(into: $0) }
                guard length > 0 else { return XCTFail("Short read at \(offset)") }
                XCTAssertEqual(bytes.first, UInt8((offset / 4096) % 251))
                offset += Int(length)
            }
            XCTAssertEqual(reader.receivedBytes, UInt64(transferred))
        }
        let tail = 64 << 10
        try check(0, unit, transferred: unit)
        // A fully drained header is still useful after a trip to the index.
        try check(size - tail, tail, transferred: unit + tail)
        try check(44, 4096, transferred: unit + tail)
        try check(4096, 4096, transferred: unit + tail)
        try check(128 << 10, 4096, transferred: unit + tail)
        try check(size - 4096, 4096, transferred: unit + tail)
        reader.cancel()
        XCTAssertEqual(reader.seek(to: 4096), -1)
        var byte: UInt8 = 0
        XCTAssertEqual(withUnsafeMutableBytes(of: &byte) { reader.read(into: $0) }, -1)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaProtocol.self]
        let other = try XCTUnwrap(MediaRangeReader(
            url: URL(string: "https://media.invalid/pinnedCache?opaque=abc%2Fdef")!,
            headers: ["Authorization": "Bearer revoked"], length: Int64(size), etag: "\"original\"",
            configuration: config, onFailure: { _ in }
        ))
        defer { other.cancel() }
        XCTAssertEqual(withUnsafeMutableBytes(of: &byte) { other.read(into: $0) }, -1)
        XCTAssertEqual(other.failure, .unauthorized)
        XCTAssertEqual(other.receivedBytes, 0)
    }

    func testPreviousWindowIsBoundedWhenLeavingFourMiBRange() throws {
        let unit = 1 << 20
        let size = 8 * unit
        let reader = try reader("pinnedCache", length: Int64(size), etag: "\"original\"")
        defer { reader.cancel() }
        var bytes = [UInt8](repeating: 0, count: 4096)
        func consume(_ count: Int) {
            var remaining = count
            while remaining > 0 {
                let n = bytes.withUnsafeMutableBytes { reader.read(into: $0) }
                guard n > 0 else { return XCTFail("Unexpected end") }
                remaining -= Int(n)
            }
        }
        consume(7 * unit)
        XCTAssertEqual(reader.receivedBytes, UInt64(7 * unit))
        XCTAssertEqual(reader.seek(to: Int64(size - 4096)), Int64(size - 4096))
        consume(4096)
        XCTAssertEqual(reader.seek(to: Int64(7 * unit - 4096)), Int64(7 * unit - 4096))
        consume(4096)
        XCTAssertEqual(reader.receivedBytes, UInt64(7 * unit + 4096))
        XCTAssertEqual(reader.seek(to: Int64(3 * unit)), Int64(3 * unit))
        consume(unit)
        XCTAssertEqual(reader.receivedBytes, UInt64(8 * unit + 4096))
    }

    func testStartMetadataSkipsHeadButChecksTheFirstRange() throws {
        for scenario in ["pinned", "pinnedChanged", "pinnedReplacement"] {
            let reader = try reader(scenario, length: 8, etag: "\"original\"")
            defer { reader.cancel() }
            XCTAssertEqual(reader.size(), 8)
            XCTAssertEqual(reader.receivedBytes, 0)
            var bytes = [UInt8](repeating: 0, count: 8)
            let count = bytes.withUnsafeMutableBytes { reader.read(into: $0) }
            if scenario == "pinned" {
                XCTAssertEqual(count, 3)
                XCTAssertEqual(reader.receivedBytes, 3)
                XCTAssertEqual(bytes.prefix(3), ArraySlice("abc".utf8))
            } else {
                XCTAssertEqual(count, -1)
                XCTAssertEqual(reader.receivedBytes, 0)
                XCTAssertEqual(reader.failure, .interrupted)
            }
        }
    }

    func testUnusableStartMetadataStillNeedsHead() throws {
        for (length, tag) in [(0, "\"original\""), (8, "W/\"weak\""), (8, "\"line\nbreak\""), (8, "unquoted")] {
            let reader = try reader("revoked", length: Int64(length), etag: tag)
            defer { reader.cancel() }
            XCTAssertEqual(reader.size(), -1)
            XCTAssertEqual(reader.failure, .unauthorized)
        }
    }

    func testSequentialRangesGrowButSeekStartsSmallAndShortReadsKeepTheirBudget() throws {
        let unit = 1 << 20
        let reader = try reader("pinnedRun", length: Int64(10 * unit), etag: "\"original\"")
        defer { reader.cancel() }
        var bytes = [UInt8](repeating: 0, count: 64 << 10)
        // The server cuts each response at one MiB, including the four-MiB
        // window. Suffix retries still use that same exclusive end.
        for index in [0, 1, 2, 3, 4, 5, 6, 8] {
            if index == 8 { XCTAssertEqual(reader.seek(to: Int64(8 * unit)), Int64(8 * unit)) }
            var consumed = 0
            while consumed < unit {
                let read = bytes.withUnsafeMutableBytes { reader.read(into: $0) }
                guard read > 0 else { return XCTFail("Stopped in MiB \(index)") }
                XCTAssertEqual(bytes[0], UInt8(index))
                XCTAssertEqual(bytes[Int(read) - 1], UInt8(index))
                consumed += Int(read)
            }
            XCTAssertEqual(consumed, unit)
        }
        XCTAssertEqual(reader.receivedBytes, UInt64(8 * unit))
        XCTAssertNil(reader.failure)
    }

    func testInterruptedReadResumesAtFirstMissingByteThenSeeks() throws {
        let reader = try reader("resume")
        defer { reader.cancel() }
        XCTAssertEqual(reader.size(), 8)
        var bytes = [UInt8](repeating: 0, count: 2)
        var result = Data()
        while true {
            let count = bytes.withUnsafeMutableBytes { reader.read(into: $0) }
            if count <= 0 {
                XCTAssertEqual(count, 0)
                break
            }
            result.append(contentsOf: bytes.prefix(Int(count)))
        }
        XCTAssertEqual(result, Data("abcdefgh".utf8))
        XCTAssertEqual(reader.seek(to: 6), 6)
        XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, 2)
        XCTAssertEqual(bytes, Array("gh".utf8))
        XCTAssertNil(reader.failure)
    }

    func testNeverAppendsAReplacementOrAnInvalidPartialResponse() throws {
        for scenario in ["full", "changed", "wrongRange", "unauthorized", "redirect"] {
            let reader = try reader(scenario)
            defer { reader.cancel() }
            var bytes = [UInt8](repeating: 0, count: 8)
            XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, 3, scenario)
            XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, -1, scenario)
            XCTAssertEqual(bytes, Array("abc".utf8) + [0, 0, 0, 0, 0], scenario)
            XCTAssertEqual(reader.failure, scenario == "unauthorized" ? .unauthorized : .interrupted)
            XCTAssertEqual(reader.seek(to: 0), -1)
        }
    }

    func testHeadMustSupplyStrongValidatorAndHonorAuthorization() throws {
        for scenario in ["weak", "revoked"] {
            let reader = try reader(scenario)
            defer { reader.cancel() }
            XCTAssertEqual(reader.size(), -1)
            XCTAssertEqual(reader.failure, scenario == "revoked" ? .unauthorized : .interrupted)
        }
    }

    func testRepeatedConnectionLossExhaustsRetriesRatherThanReturningEOF() throws {
        let reader = try reader("disconnected")
        defer { reader.cancel() }
        var bytes = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, 3)
        XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, -1)
        XCTAssertEqual(MediaProtocol.disconnects.wait(timeout: .now()), .success)
        XCTAssertEqual(MediaProtocol.disconnects.wait(timeout: .now()), .success)
        XCTAssertEqual(MediaProtocol.disconnects.wait(timeout: .now()), .timedOut)
        XCTAssertEqual(reader.failure, .interrupted)
    }

    func testCancellationWakesBlockedReadWithoutReportingFailure() throws {
        let reader = try reader("stall")
        let finished = expectation(description: "read returned")
        DispatchQueue.global().async {
            var bytes = [UInt8](repeating: 0, count: 8)
            XCTAssertEqual(bytes.withUnsafeMutableBytes { reader.read(into: $0) }, -1)
            finished.fulfill()
        }
        XCTAssertEqual(MediaProtocol.stalled.wait(timeout: .now() + 2), .success)
        reader.cancel()
        wait(for: [finished], timeout: 2)
        XCTAssertNil(reader.failure)
    }
}

private final class MediaProtocol: URLProtocol, @unchecked Sendable {
    static let stalled = DispatchSemaphore(value: 0)
    static let disconnects = DispatchSemaphore(value: 0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        XCTAssertEqual(url.host, "media.invalid")
        XCTAssertEqual(url.query, "opaque=abc%2Fdef")
        if scenario == "pinnedCache", request.value(forHTTPHeaderField: "Authorization") == "Bearer revoked" {
            let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Extra"), "supplied")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        var fields = ["ETag": "\"original\"", "Content-Length": "8"]
        var status = 200
        var body = ""
        if request.httpMethod == "HEAD" {
            XCTAssertFalse(scenario.hasPrefix("pinned"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
            if scenario == "weak" { fields["ETag"] = "W/\"original\"" }
            if scenario == "revoked" { status = 401 }
        } else {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"original\"")
            status = 206
            if scenario == "pinnedCache" {
                let range = request.value(forHTTPHeaderField: "Range") ?? ""
                let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                guard bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < 8 << 20 else {
                    XCTFail("Invalid range")
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                let count = bounds[1] + 1 - bounds[0]
                fields["Content-Length"] = String(count)
                fields["Content-Range"] = "bytes \(bounds[0])-\(bounds[1])/\(8 << 20)"
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                var data = Data()
                for offset in stride(from: bounds[0], through: bounds[1], by: 4096) {
                    data.append(Data(repeating: UInt8((offset / 4096) % 251), count: min(4096, count - data.count)))
                }
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if scenario == "pinnedRun" {
                let unit = 1 << 20
                let bounds = [0: 1, 1: 3, 2: 3, 3: 7, 4: 7, 5: 7, 6: 7, 8: 9]
                let range = request.value(forHTTPHeaderField: "Range")
                guard let (start, end) = bounds.first(where: {
                    range == "bytes=\($0.key * unit)-\($0.value * unit - 1)"
                }) else {
                    XCTFail("Unexpected sequential range")
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                fields["Content-Length"] = String((end - start) * unit)
                fields["Content-Range"] = "bytes \(start * unit)-\(end * unit - 1)/\(10 * unit)"
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: UInt8(start), count: unit))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            switch request.value(forHTTPHeaderField: "Range") {
            case "bytes=0-7":
                if scenario == "stall" { Self.stalled.signal(); return }
                fields["Content-Range"] = "bytes 0-7/8"
                if scenario == "pinnedChanged" { fields["ETag"] = "\"new\"" }
                if scenario == "pinnedReplacement" { status = 200 }
                body = "abc" // short body: only 3 of the promised 8 bytes arrive
            case "bytes=3-7":
                fields["Content-Length"] = "5"
                fields["Content-Range"] = "bytes 3-7/8"
                body = "defgh"
                switch scenario {
                case "disconnected":
                    Self.disconnects.signal()
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    return
                case "full": status = 200; fields["Content-Length"] = "8"; body = "replaced"
                case "changed": fields["ETag"] = "\"new\""
                case "wrongRange": fields["Content-Range"] = "bytes 2-6/8"
                case "unauthorized": status = 401
                case "redirect":
                    let target = URL(string: "https://other.invalid/")!
                    let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
                                                  headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                    return
                default: break
                }
            case "bytes=6-7":
                fields["Content-Length"] = "2"
                fields["Content-Range"] = "bytes 6-7/8"
                body = "gh"
            default: XCTFail("Unexpected byte range"); status = 416
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
