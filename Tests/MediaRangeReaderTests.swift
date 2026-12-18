import Foundation
import XCTest
@testable import Seikai

final class MediaRangeReaderTests: XCTestCase {
    private func reader(_ scenario: String) throws -> MediaRangeReader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaProtocol.self]
        return try XCTUnwrap(MediaRangeReader(
            url: URL(string: "https://media.invalid/\(scenario)?opaque=abc%2Fdef")!,
            headers: ["Authorization": "Bearer fixture", "X-Extra": "supplied"],
            configuration: config, onFailure: { _ in }
        ))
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
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Extra"), "supplied")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        var fields = ["ETag": "\"original\"", "Content-Length": "8"]
        var status = 200
        var body = ""
        if request.httpMethod == "HEAD" {
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
            if scenario == "weak" { fields["ETag"] = "W/\"original\"" }
            if scenario == "revoked" { status = 401 }
        } else {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"original\"")
            status = 206
            switch request.value(forHTTPHeaderField: "Range") {
            case "bytes=0-7":
                if scenario == "stall" { Self.stalled.signal(); return }
                fields["Content-Range"] = "bytes 0-7/8"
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
