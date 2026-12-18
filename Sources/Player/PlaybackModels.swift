import Foundation

enum SkipMode: String, Sendable {
    case off, button, auto

    init(defaults: UserDefaults) {
        self = defaults.string(forKey: "pref.skipMode").flatMap(Self.init(rawValue:))
            ?? (defaults.bool(forKey: "pref.autoSkip") ? .auto : .button)
    }
}

struct SkipRequest: Equatable {
    let playback: String
    let durationMs: Int

    init?(playback: String?, duration: Double, confirmed: Bool, mode: SkipMode) {
        guard let playback, confirmed, mode != .off, (0.001...86400).contains(duration) else { return nil }
        self.playback = playback
        durationMs = Int((duration * 1000).rounded())
    }
}

extension SeikaiClient {
    func skipSegments(playback: String, durationMs: Int) async -> [PlayerSkipSegment] {
        struct Response: Decodable, Sendable {
            struct Interval: Decodable, Sendable {
                let kind: String
                let startMs, endMs: Int
            }
            let items: [Interval]
        }

        let query = [URLQueryItem(name: "durationMs", value: String(durationMs))]
        guard let response: Response = try? await get("/v1/playbacks/\(playback)/skips", query: query) else { return [] }
        return response.items.compactMap { item in
            guard item.startMs >= 0, item.startMs < item.endMs, item.endMs <= durationMs else { return nil }
            let title: String
            switch item.kind {
            case "opening", "mixed-opening": title = "Skip Opening"
            case "ending", "mixed-ending": title = "Skip Ending"
            case "recap": title = "Skip Recap"
            default: return nil
            }
            return PlayerSkipSegment(key: "\(item.kind):\(item.startMs):\(item.endMs)",
                                     start: Double(item.startMs) / 1000, end: Double(item.endMs) / 1000,
                                     title: title)
        }
    }
}

public struct PlaybackItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let mediaId: Int
    public let animeTitle: String
    public let episodeNumber: Int
    public let episodeTitle: String
    public let url: URL
    public let headers: [String: String]
    public let resumeTime: Double
}


public struct PlaybackMetrics: Codable, Sendable {
    public var startupTTFFMs: Int?
    public var urlResolutionMs: Int?
    public var lastNextTransitionMs: Int?
}

/// Capture each position before leaving the main actor. A later backward seek must win,
/// and closing a session must never overtake the last write for that session.
@MainActor
final class PlaybackWriter {
    private let client: SeikaiClient
    private let playback: String
    private let episode: String
    private var seq = 0
    private var pending: Task<Void, Never>?
    private var obsolete = false
    private var queued: ProgressUpdate?

    init(client: SeikaiClient, playback: String, episode: String) {
        self.client = client
        self.playback = playback
        self.episode = episode
    }

    func save(position: Double, duration: Double, ended: Bool) {
        guard position.isFinite, (0.001...86400).contains(duration), !obsolete else { return }
        seq += 1
        let update = ProgressUpdate(playbackId: playback, seq: seq,
            positionMs: Int((min(duration, max(0, position)) * 1000).rounded()),
            durationMs: Int((duration * 1000).rounded()), ended: ended)
        if pending != nil {
            queued = update
            return
        }
        pending = Task { await drain(startingWith: update) }
    }

    private func drain(startingWith first: ProgressUpdate) async {
        defer { pending = nil; queued = nil }
        var update = first
        while true {
            do {
                try await send(update)
            } catch {
                // A lost response may have committed. Reusing its sequence would trigger
                // the same conflict as a different playback taking over the episode.
                if queued == nil, Self.transient(error) {
                    try? await Task.sleep(for: .milliseconds(250))
                    if queued == nil {
                        seq += 1
                        update.seq = seq
                        try? await send(update)
                    }
                }
            }
            guard let next = queued, !obsolete else { return }
            queued = nil
            update = next
        }
    }

    private static func transient(_ error: Error) -> Bool {
        if case SeikaiClientError.httpError(let code, _) = error { return code >= 500 }
        return error is URLError
    }

    private func send(_ update: ProgressUpdate) async throws {
        do { try await client.save(update, episode: episode) }
        catch SeikaiClientError.httpError(let code, _) where code == 401 || code == 409 {
            obsolete = true
        }
    }

    func flush() async { await pending?.value }

    func finish() -> Task<Void, Never> {
        Task {
            await flush()
            try? await client.stop(playback)
        }
    }
}
