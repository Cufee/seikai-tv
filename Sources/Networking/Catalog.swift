import Foundation

extension SeikaiClient {
    public func home() async throws -> LibrarySnapshot {
        let home: CatalogHome = try await get("/v1/home")
        return try LibrarySnapshot(home: home, artwork: artwork)
    }

    public func show(_ id: Int, waitForDetails: Bool = false) async throws -> (AnimeEntry, [AnimeEpisode]) {
        let detail: CatalogDetail = try await get("/v1/shows/\(id)", waitForDetails: waitForDetails)
        return try detail.entry(for: id, artwork: artwork)
    }

    func episodeTitles(_ id: Int) async -> EpisodeTitles {
        (try? await get("/v1/shows/\(id)/episode-titles")) ?? EpisodeTitles()
    }

    public func setListStatus(mediaId: Int, status: String?) async throws {
        let path = "/v1/me/list/\(mediaId)"
        guard let status else {
            try await write(path, method: "DELETE")
            return
        }
        guard let list = CatalogListStatus(viewStatus: status) else {
            throw SeikaiClientError.httpError(400, "Unsupported list status")
        }
        let body = ["status": list.rawValue]
        do {
            try await write(path, method: "PUT", body: body)
        } catch SeikaiClientError.httpError(404, _) {
            // A poster menu can add a show before its detail has ever been cached.
            // PUT needs that cache entry, but never populates it itself.
            _ = try await show(mediaId)
            try await write(path, method: "PUT", body: body)
        }
    }

    func browse(_ request: BrowseRequest) async throws -> (
        items: [BaseAnime], page: Int, hasNext: Bool, freshness: CatalogFreshness?
    ) {
        let response: CatalogPage = try await get("/v1/browse", query: request.queryItems)
        let items = try response.items.map { try $0.media(artwork: artwork) }
        return (items, response.page, response.hasNext && response.page < 1000, response.freshness)
    }

    func schedule(utcDate: String) async throws -> SchedulePage {
        struct Response: Decodable, Sendable {
            struct Item: Decodable, Sendable {
                let show: CatalogShow
                let episode: Int
                let airingAt: Int64
            }
            let items: [Item]
            let stale: Bool?
            let asOf: String?
        }

        // get() reports 202 as unavailable outside browse and detail. Schedule's
        // worker advertises a three-second poll; don't poll 429/503 responses.
        for attempt in 0...12 {
            do {
                let response: Response = try await get("/v1/schedule", query: [.init(name: "date", value: utcDate)])
                if !response.items.isEmpty || response.stale != true {
                    let items = try response.items.map {
                        Airing(anime: try $0.show.media(artwork: artwork), episode: $0.episode,
                               time: Date(timeIntervalSince1970: Double($0.airingAt)))
                    }
                    return SchedulePage(items: items, freshness: CatalogFreshness(stale: response.stale, asOf: response.asOf))
                }
            } catch SeikaiClientError.unavailable where attempt < 12 {
                // A queued day or a stale empty page may still be refreshing.
            }
            if attempt < 12 { try await Task.sleep(for: .seconds(3)) }
        }
        throw SeikaiClientError.unavailable("The schedule is still refreshing. Try again in a moment.")
    }
}

struct Airing: Identifiable, Sendable {
    let anime: BaseAnime
    let episode: Int
    let time: Date

    var id: String { "\(anime.id):\(episode):\(Int(time.timeIntervalSince1970))" }
}

struct SchedulePage: Sendable {
    let items: [Airing]
    let freshness: CatalogFreshness?
    let loadedAt = Date()
}

/// The public endpoint takes a UTC date, while a viewer chooses a local calendar day.
struct ScheduleDay: Hashable, Sendable {
    let start: Date
    let end: Date

    init(_ date: Date, calendar: Calendar = .current) {
        let interval = calendar.dateInterval(of: .day, for: date)!
        start = interval.start
        end = interval.end
    }

    var utcDates: [String] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        var dates: [String] = []
        var midnight = utc.startOfDay(for: start)
        while midnight < end {
            dates.append(midnight.ISO8601Format(.iso8601.year().month().day()))
            midnight = utc.date(byAdding: .day, value: 1, to: midnight)!
        }
        return dates
    }

    func airings(in pages: [String: SchedulePage]) -> [Airing] {
        var seen = Set<String>()
        return utcDates.compactMap { pages[$0] }.flatMap(\.items).filter {
            start <= $0.time && $0.time < end && seen.insert($0.id).inserted
        }.sorted { $0.time < $1.time }
    }
}

/// The server's assessment at fetch time. A stale page is still a usable response.
public struct CatalogFreshness: Equatable, Sendable {
    public let stale: Bool
    public let asOf: Date?

    let detailsPending: Bool

    init?(stale: Bool?, asOf: String?, detailsPending: Bool? = nil) {
        guard let stale else { return nil }
        self.stale = stale
        self.detailsPending = stale && detailsPending == true
        self.asOf = asOf.flatMap { timestamp in
            (try? Date(timestamp, strategy: .iso8601.time(includingFractionalSeconds: true)))
                ?? (try? Date(timestamp, strategy: .iso8601))
        }
    }

    /// A fresh page must not hide a stale one already on screen.
    static func oldest(_ lhs: Self?, _ rhs: Self?) -> Self? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        if lhs.stale != rhs.stale { return lhs.stale ? lhs : rhs }
        return (lhs.asOf ?? .distantFuture) < (rhs.asOf ?? .distantFuture) ? lhs : rhs
    }
}

struct BrowseRequest: Hashable, Sendable {
    let sort: SearchSort
    var page = 1
    var query: String = ""
    var genres: [String] = []
    var season: AnimeSeason.Name?
    var year: Int?
    var status: String?
    var format: String?
    var minScore: Int?

    var queryItems: [URLQueryItem] {
        var items = [URLQueryItem(name: "sort", value: sort.apiSort), URLQueryItem(name: "page", value: String(page))]
        if !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        items += genres.map { URLQueryItem(name: "genre", value: $0) }
        if let season { items.append(URLQueryItem(name: "season", value: season.rawValue)) }
        if let year { items.append(URLQueryItem(name: "year", value: String(year))) }
        if let status { items.append(URLQueryItem(name: "status", value: status)) }
        if let format { items.append(URLQueryItem(name: "format", value: format)) }
        if let minScore { items.append(URLQueryItem(name: "minScore", value: String(minScore))) }
        return items
    }
}

extension BrowseRequest {
    /// Discover always requests a specific season and year together.
    init(sort: SearchSort, season: AnimeSeason, status: String? = nil, minScore: Int? = nil) {
        self.init(sort: sort, season: season.name, year: season.year, status: status, minScore: minScore)
    }
}

enum CatalogListStatus: String, Decodable, CaseIterable, Sendable {
    case watching, planned, completed, dropped

    var viewStatus: String {
        switch self {
        case .watching: "CURRENT"
        case .planned: "PLANNING"
        case .completed: "COMPLETED"
        case .dropped: "DROPPED"
        }
    }

    init?(viewStatus: String) {
        guard let status = Self.allCases.first(where: { $0.viewStatus == viewStatus }) else { return nil }
        self = status
    }
}

struct CatalogHome: Decodable, Sendable {
    struct ListItem: Decodable, Sendable {
        let show: CatalogShow
        let status: CatalogListStatus
    }

    struct Save: Decodable, Sendable {
        let show: CatalogShow
        let episodeId: String
        let positionMs: Int
        let durationMs: Int
        let completed: Bool
    }

    let library: [ListItem]
    let recent: [Save]
}

struct CatalogPage: Decodable, Sendable {
    let items: [CatalogShow]
    let page: Int
    let hasNext: Bool
    let stale: Bool?
    let asOf: String?
    var freshness: CatalogFreshness? { CatalogFreshness(stale: stale, asOf: asOf) }
}

struct CatalogShow: Decodable, Sendable {
    let id: String
    let title: String
    let cover: String?
    let banner: String?
    let year: Int
    let format: String
    let status: String
    let score: Int
    let genres: [String]?
    let description: String?

    func media(artwork: (String?) -> URL?, episodeCount: Int? = nil) throws -> BaseAnime {
        guard let number = Int32(id), number > 0, String(number) == id else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid catalog show ID"))
        }
        // The detail array contains released episodes, not a planned series total.
        let total = status == "FINISHED" && (episodeCount ?? 0) > 0 ? episodeCount : nil
        return BaseAnime(
            id: Int(number), idMal: nil,
            title: MediaTitle(romaji: nil, english: nil, native: nil, userPreferred: title),
            coverImage: (artwork(cover) ?? artwork("/v1/covers/\(id)")).map {
                MediaCoverImage(extraLarge: nil, large: $0.absoluteString, medium: nil, color: nil)
            },
            bannerImage: (artwork(banner) ?? artwork("/v1/banners/\(id)"))?.absoluteString, episodes: total,
            format: format.isEmpty ? nil : format, status: status.isEmpty ? nil : status,
            season: nil, seasonYear: year > 0 ? year : nil, meanScore: score > 0 ? score : nil,
            description: description, genres: genres, synonyms: nil, duration: nil, isAdult: false,
            countryOfOrigin: nil, startDate: nil, nextAiringEpisode: nil
        )
    }
}

struct EpisodeTitles: Decodable, Sendable {
    private var titles: [String: String]
    let retryAfter: Int?

    init() {
        titles = [:]
        retryAfter = nil
    }

    mutating func merge(_ response: Self) {
        titles.merge(response.titles) { _, updated in updated }
    }

    func label(for episode: AnimeEpisode) -> String {
        guard episode.resolvedTitle == nil, let id = episode.baseAnime?.id,
              let title = titles["\(id):\(episode.episodeNumber)"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title != episode.numberedTitle else { return episode.numberedTitle }
        return "E\(episode.episodeNumber) · \(title)"
    }
}

struct CatalogViewer: Decodable, Sendable {
    struct Progress: Decodable, Sendable {
        let positionMs, durationMs: Int
        let completed: Bool
    }

    let showId: String
    let progress: [String: Progress]
    let episodeId, action: String?
}

struct CatalogDetail: Decodable, Sendable {
    struct Episode: Decodable, Sendable {
        let id: String
        let number: Int
        let title: String
    }

    struct Related: Decodable, Sendable {
        let relation: String
        let show: CatalogShow
    }

    let show: CatalogShow
    let episodes: [Episode]
    let related: [Related]?
    let stale: Bool?
    let asOf: String?
    let detailsPending: Bool?
    var freshness: CatalogFreshness? { CatalogFreshness(stale: stale, asOf: asOf, detailsPending: detailsPending) }

    func entry(for id: Int, artwork: (String?) -> URL?) throws -> (AnimeEntry, [AnimeEpisode]) {
        let media = try show.media(artwork: artwork, episodeCount: episodes.count)
        guard media.id == id else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unexpected catalog show ID"))
        }
        let queue = try episodes.map { episode in
            guard episode.number > 0, episode.id == "\(id):\(episode.number)" else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unexpected catalog episode ID"))
            }
            return AnimeEpisode(media: media, number: episode.number, title: episode.title,
                                thumbnail: artwork("/v1/thumbnails/\(episode.id)"))
        }
        var seen: Set = [id]
        let titles = (related ?? []).compactMap { item -> AnimeEntry.Related? in
            guard let anime = try? item.show.media(artwork: artwork), seen.insert(anime.id).inserted else { return nil }
            return AnimeEntry.Related(anime: anime, relation: item.relation)
        }.sorted { ($0.anime.seasonYear ?? .max) < ($1.anime.seasonYear ?? .max) }
        let entry = AnimeEntry(freshness: freshness, mediaId: id, media: media, listData: nil, episodes: queue, nextEpisode: nil,
                               otherSeasons: titles.filter(\.isSeason), otherMedia: titles.filter { !$0.isSeason })
        return (entry, queue)
    }
}

extension AnimeEpisode {
    init(media: BaseAnime, number: Int, title: String? = nil, thumbnail: URL? = nil) {
        let label = "Episode \(number)"
        self.init(
            type: nil, displayTitle: title ?? label, episodeTitle: title == label ? nil : title,
            episodeNumber: number, progressNumber: number, aniDBEpisode: nil, absoluteEpisodeNumber: nil,
            localFile: nil, isDownloaded: nil,
            episodeMetadata: thumbnail.map {
                EpisodeMetadata(anidbId: nil, image: $0.absoluteString, title: nil, summary: nil,
                                overview: nil, length: nil, airDate: nil)
            }, baseAnime: media
        )
    }
}
