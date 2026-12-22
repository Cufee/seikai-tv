import Foundation

enum SeikaiClientError: LocalizedError {
    case httpError(Int, String)
    case unavailable(String)

    var canTryAnotherRelease: Bool {
        switch self {
        case .httpError(404, _), .httpError(422, _), .httpError(503, _): true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .httpError(_, let message), .unavailable(let message): message
        }
    }

    static func viewerMessage(for error: Error, host: String) -> String {
        if let error = error as? SeikaiClientError { return error.localizedDescription }
        if error is DecodingError { return "Couldn't read the response from \(host)." }
        return "Can't reach \(host). Check your connection and try again."
    }
}

struct Pairing: Decodable, Sendable {
    let id, code, secret, verificationUrl: String
    let interval: Int
    let expiresAt: Date
    let demo: Bool?
}

struct DeviceGrant: Codable, Sendable {
    let deviceId, token: String
    let expiresAt: Date
}

struct PairedAccount: Codable, Sendable {
    let name: String
    let grant: DeviceGrant
}

public struct Release: Decodable, Sendable, Identifiable, Equatable {
    public let id, title: String
    private let kind, provider, resolution: String?
    private let slow, unseeded: Bool?

    var canPreferQuality: Bool { slow != true && unseeded != true }

    var videoResolution: String? {
        let pattern = #/\b[1-9][0-9]{2,3}p\b/#
        if let resolution {
            return resolution.wholeMatch(of: pattern) == nil ? nil : resolution
        }
        // Older servers only include the quality in the release label.
        let matches = title.lowercased().matches(of: pattern)
        return matches.count == 1 ? String(matches[0].output) : nil
    }

    var isProviderTorrent: Bool { kind == "torrent" && provider?.isEmpty == false }

    var originLabel: String? {
        switch kind {
        case "local": return "Local"
        case "torrent":
            guard let provider, !provider.isEmpty else { return "Torrent" }
            return "Torrent · \(provider)"
        default: return nil
        }
    }
}

enum PlaybackSelection: String, Sendable {
    case automatic, retry
}

struct Playback: Decodable, Sendable {
    let id, sourceId, url: String
    let positionMs: Int
    let length: Int64?
    let etag: String?
}

struct ProgressUpdate: Encodable, Sendable {
    let playbackId: String
    var seq: Int
    let positionMs, durationMs: Int
    let ended: Bool
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A client never changes grants. Pending saves and late responses belong to the original device.
public final class SeikaiClient: Sendable {
    static let origin: URL? = {
        #if targetEnvironment(simulator)
        return URL(string: "http://localhost:43983")
        #else
        let host = Bundle.main.object(forInfoDictionaryKey: "SeikaiHost") as? String ?? ""
        #if os(macOS)
        if host.isEmpty { return URL(string: "http://localhost:43983") }
        #endif
        return serverOrigin(host)
        #endif
    }()

    static func serverOrigin(_ host: String) -> URL? {
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let name = parts.first, !name.isEmpty,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        if parts.count == 2 {
            guard let port = UInt16(parts[1]), port > 0, String(port) == parts[1] else { return nil }
        }
        return URL(string: "https://" + host.lowercased())
    }

    let host = origin?.host() ?? ""
    private let session: URLSession
    private let grant: DeviceGrant?
    private let revoked: @MainActor @Sendable (String) -> Void
    private let cooldown = CatalogCooldown()

    init(grant: DeviceGrant? = nil, configuration: URLSessionConfiguration = .ephemeral,
         revoked: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        self.grant = grant
        self.revoked = revoked
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    var headers: [String: String] {
        guard let grant else { return [:] }
        return ["Authorization": "Bearer \(grant.token)"]
    }

    static func resolve(_ path: String) throws -> URL {
        guard let origin, let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              url.scheme == origin.scheme, url.host() == origin.host(), url.port == origin.port,
              url.user == nil, url.password == nil, url.fragment == nil else { throw URLError(.badURL) }
        return url
    }

    func artwork(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        return try? Self.resolve(path)
    }

    struct ImageRetry: Error {
        let seconds: Int
        let busy: Bool
    }

    func image(_ url: URL) async throws -> Data {
        var imageURL = try Self.resolve(url.absoluteString)
        // Keep the history-only route intact. Only Seikai episode stills support this size.
        if imageURL.path.range(of: "^/v1/thumbnails/[0-9]+:[0-9]+(/saved)?$", options: .regularExpression) != nil,
           var parts = URLComponents(url: imageURL, resolvingAgainstBaseURL: false) {
            let items = (parts.queryItems ?? []).filter { $0.name != "quality" }
            parts.queryItems = items + [URLQueryItem(name: "quality", value: "large")]
            guard let large = parts.url else { throw URLError(.badURL) }
            imageURL = large
        }
        var request = URLRequest(url: imageURL, timeoutInterval: 8)
        request.allHTTPHeaderFields = headers
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let code = http.statusCode
        if code == 401, let grant { await revoked(grant.deviceId) }
        if code == 408 || code == 429 || (500...599).contains(code) ||
            (code == 404 && !imageURL.path.hasSuffix("/saved") && http.value(forHTTPHeaderField: "Retry-After") != nil) {
            throw ImageRetry(seconds: Self.retryDelay(http, fallback: 1),
                             busy: http.value(forHTTPHeaderField: "X-Artwork-Busy") == "1")
        }
        guard code == 200 else { throw SeikaiClientError.httpError(code, "Artwork unavailable.") }
        return data
    }

    func pair() async throws -> Pairing {
        guard let origin = Self.origin else {
            throw SeikaiClientError.unavailable("Set SEIKAI_HOST in Local.xcconfig and rebuild to connect to a server.")
        }
        let pairing: Pairing = try await post("/v1/pairings", ["deviceName": PlatformCopy.deviceName])
        guard pairing.verificationUrl == origin.absoluteString + "/#pair" else { throw URLError(.badURL) }
        return pairing
    }

    func poll(_ pairing: Pairing) async throws -> String? {
        struct Approval: Decodable { let account: String? }
        let approval: Approval = try await post("/v1/pairings/\(pairing.id)/poll", ["secret": pairing.secret])
        return approval.account
    }

    func exchange(_ pairing: Pairing) async throws -> DeviceGrant {
        try await post("/v1/pairings/\(pairing.id)/exchange", ["secret": pairing.secret])
    }

    func releases(_ episode: String, forPlayback: Bool = false) async throws -> [Release] {
        struct Sources: Decodable, Sendable { let items: [Release]; let playbackConfigured: Bool? }
        let path = "/v1/episodes/\(episode)/sources"
        let sources: Sources
        if forPlayback {
            let body = try JSONEncoder().encode(["play": true])
            let (data, _) = try await request(Self.resolve(path), method: "POST", body: body)
            sources = try JSONDecoder().decode(Sources.self, from: data)
        } else {
            sources = try await get(path)
        }
        guard sources.playbackConfigured != false else {
            throw SeikaiClientError.unavailable("Playback isn’t set up on this server yet.")
        }
        return sources.items
    }

    func start(_ episode: String, source: Release, alternate: PlaybackSelection? = nil) async throws -> Playback {
        let body = try JSONEncoder().encode(["episodeId": episode, "sourceId": source.id])
        let (data, _) = try await request(Self.resolve("/v1/playbacks"), method: "POST", body: body,
                                          alternate: source.isProviderTorrent ? alternate : nil)
        return try JSONDecoder().decode(Playback.self, from: data)
    }

    func save(_ update: ProgressUpdate, episode: String) async throws {
        _ = try await request(Self.resolve("/v1/progress/\(episode)"), method: "PUT", body: JSONEncoder().encode(update))
    }

    func setContinueWatchingHidden(_ hidden: Bool, mediaId: Int) async throws {
        try await write("/v1/me/continue-watching/\(mediaId)", method: hidden ? "DELETE" : "PUT")
    }

    /// A cold catalog can return 202 until the parallel show request warms it. Only then retry.
    func viewer(_ id: Int) async throws -> CatalogViewer? {
        guard grant != nil else { throw URLError(.userAuthenticationRequired) }
        let (data, response) = try await request(Self.resolve("/v1/shows/\(id)/viewer"))
        guard response.statusCode != 202 else { return nil }
        return try JSONDecoder().decode(CatalogViewer.self, from: data)
    }

    func stop(_ id: String) async throws {
        try await write("/v1/playbacks/\(id)", method: "DELETE")
    }

    /// One observation per Play. Never attach a viewer, episode or playback identifier.
    func reportStartup(elapsed: Int, media: Int?, resumed: Bool) async {
        guard grant != nil, (0...300_000).contains(elapsed) else { return }
        struct Event: Encodable {
            let elapsedMs: Int
            let mediaMs: Int?
            let resumed: Bool?
            let failed: Bool
        }
        let event = Event(elapsedMs: elapsed, mediaMs: media, resumed: media == nil ? nil : resumed, failed: media == nil)
        _ = try? await request(Self.resolve("/v1/device-timings"), method: "POST", body: JSONEncoder().encode(event))
    }

    func get<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem] = [],
                                      waitForDetails: Bool = false) async throws -> T {
        var url = try Self.resolve(path)
        if !query.isEmpty {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let encoded = components.url else { throw URLError(.badURL) }
            url = encoded
        }
        let catalog = path == "/v1/browse" || path == "/v1/schedule" || path.hasPrefix("/v1/shows/")
        let deadline = Date().addingTimeInterval(waitForDetails ? 12 : 60)
        while true {
            try Task.checkCancellation()
            let (data, response) = try await request(url, waitForDetails: waitForDetails)
            if response.statusCode != 202 && response.statusCode != 503 {
                return try JSONDecoder().decode(T.self, from: data)
            }
            let delay = Self.retryDelay(response, fallback: 3)
            guard catalog, Double(delay) <= deadline.timeIntervalSinceNow else { break }
            try await Task.sleep(for: .seconds(delay))
        }
        throw SeikaiClientError.unavailable("Seikai is still loading this. Try again in a moment.")
    }

    func write(_ path: String, method: String, body: [String: String] = [:]) async throws {
        _ = try await request(Self.resolve(path), method: method, body: JSONEncoder().encode(body))
    }

    private func post<T: Decodable>(_ path: String, _ body: [String: String]) async throws -> T {
        let (data, _) = try await request(Self.resolve(path), method: "POST", body: JSONEncoder().encode(body))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(string, strategy: .iso8601.time(includingFractionalSeconds: true)) { return date }
            return try Date(string, strategy: .iso8601)
        }
        return try decoder.decode(T.self, from: data)
    }

    private static func retryDelay(_ response: HTTPURLResponse, fallback: Int) -> Int {
        max(1, Int(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? fallback)
    }

    private func request(_ url: URL, method: String = "GET", body: Data? = nil,
                         alternate: PlaybackSelection? = nil, retrySourceLookup: Bool = true,
                         waitForDetails: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let catalog = method == "GET" && (url.path == "/v1/browse" || url.path == "/v1/schedule" || url.path.hasPrefix("/v1/shows/"))
        if catalog { try await cooldown.check(url) }
        var request = URLRequest(url: url)
        if method == "POST", url.path == "/v1/playbacks" { request.timeoutInterval = 45 }
        if url.path == "/v1/device-timings" { request.timeoutInterval = 3 }
        if url.path.hasSuffix("/viewer") { request.timeoutInterval = 2 }
        if url.path == "/v1/home" || url.path.hasPrefix("/v1/progress/") || method == "DELETE" {
            request.timeoutInterval = 6
        }
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        if waitForDetails { request.setValue("wait=4", forHTTPHeaderField: "Prefer") }
        if let alternate {
            // Bound metadata discovery only. Native playback and resume keep their normal range behavior.
            request.setValue("1", forHTTPHeaderField: "X-Seikai-Alternate")
            request.setValue(alternate.rawValue, forHTTPHeaderField: "X-Seikai-Selection")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let code = http.statusCode
        if code == 401, let grant { await revoked(grant.deviceId) }
        if url.path.hasPrefix("/v1/episodes/"), url.path.hasSuffix("/sources") {
            // Old servers may answer the unknown route with a plain 404.
            // A JSON 404 identifies a missing episode on a current server.
            if method == "POST", code == 405 || (code == 404 && http.mimeType != "application/json") {
                return try await self.request(url, retrySourceLookup: retrySourceLookup)
            }
            // Discovery is safe to repeat on a short server hint. Keep the
            // same intent and never repeat session creation.
            if code == 503, retrySourceLookup, let value = http.value(forHTTPHeaderField: "Retry-After"),
               let delay = Int(value), (1...5).contains(delay) {
                try await Task.sleep(for: .seconds(delay))
                return try await self.request(url, method: method, body: body, retrySourceLookup: false)
            }
        }
        if code == 422, url.path == "/v1/playbacks" {
            throw SeikaiClientError.httpError(code, "This release doesn’t match the episode. Choose another source.")
        }
        if code == 503, url.path == "/v1/playbacks" {
            if let value = http.value(forHTTPHeaderField: "Retry-After"), let delay = Int(value), delay > 0 {
                throw SeikaiClientError.unavailable("Seikai is busy. Try again in \(delay) seconds.")
            }
            struct Failure: Decodable { let error: String }
            let detail = try? JSONDecoder().decode(Failure.self, from: data)
            if http.value(forHTTPHeaderField: "X-Seikai-Error") == "metadata" ||
                detail?.error == "Couldn’t reach this release. Try another source." {
                throw SeikaiClientError.httpError(code, "Couldn’t reach this release. Try again or choose another source.")
            }
            throw SeikaiClientError.httpError(code, "Seikai couldn’t start playback. Try again or choose another source.")
        }
        // A preview can arrive just before the shared refresh is due.
        // The details loop honors the same deadline for both busy responses.
        if waitForDetails, method == "GET", code == 503, url.path.hasPrefix("/v1/shows/"),
           let value = http.value(forHTTPHeaderField: "Retry-After"), let delay = Int(value),
           (1...3).contains(delay) {
            await cooldown.deferRead(url, seconds: delay)
            return (data, http)
        }
        if code == 429 || code == 503 {
            let delay = Self.retryDelay(http, fallback: 15)
            if catalog {
                await cooldown.deferRead(url, seconds: delay)
            }
            throw SeikaiClientError.httpError(code, "Seikai is busy. Try again in \(delay) seconds.")
        }
        guard (200..<300).contains(code) else {
            throw SeikaiClientError.httpError(code, code == 404 ? "This is no longer available." : "Seikai couldn’t complete the request (\(code)).")
        }
        return (data, http)
    }
}

private actor CatalogCooldown {
    private var deadlines: [URL: Date] = [:]

    func deferRead(_ url: URL, seconds: Int) {
        deadlines[url] = Date().addingTimeInterval(Double(seconds))
    }

    func check(_ url: URL) throws {
        guard let deadline = deadlines[url] else { return }
        guard deadline <= .now else {
            throw SeikaiClientError.unavailable("Try again in \(Int(ceil(deadline.timeIntervalSinceNow))) seconds.")
        }
        deadlines[url] = nil
    }
}
