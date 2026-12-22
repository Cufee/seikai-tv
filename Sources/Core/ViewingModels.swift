import Foundation

public struct MediaTitle: Decodable, Sendable, Hashable {
    public let romaji: String?
    public let english: String?
    public let native: String?
    public let userPreferred: String?

    public var display: String {
        [english, userPreferred, romaji, native]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "Untitled"
    }
}

public struct MediaCoverImage: Decodable, Sendable, Hashable {
    public let extraLarge: String?
    public let large: String?
    public let medium: String?
    public let color: String?

    public var best: String? { extraLarge ?? large ?? medium }
}

public struct BaseAnime: Decodable, Sendable, Identifiable, Hashable {
    public let id: Int
    public let idMal: Int?
    public let title: MediaTitle?
    public let coverImage: MediaCoverImage?
    public let bannerImage: String?
    public let episodes: Int?
    public let format: String?
    public let status: String?
    public let season: String?
    public let seasonYear: Int?
    public let meanScore: Int?
    public let description: String?
    public let genres: [String]?
    public let synonyms: [String]?
    public let duration: Int?
    public let isAdult: Bool?
    /// ISO country code of the production: "JP", "CN", "KR".
    public let countryOfOrigin: String?
    public let startDate: FuzzyDate?
    public let nextAiringEpisode: NextAiringEpisode?

    /// AniList dates may lack the day, or the month and the day.
    public struct FuzzyDate: Decodable, Sendable, Hashable {
        public let year: Int?
        public let month: Int?
        public let day: Int?

        /// The date when all three parts are known.
        public var date: Date? {
            guard let year, let month, let day else { return nil }
            return Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: day))
        }
    }

    public struct NextAiringEpisode: Decodable, Sendable, Hashable {
        public let airingAt: Int?
        public let timeUntilAiring: Int?
        public let episode: Int?
    }

    public var displayTitle: String { title?.display ?? "Untitled" }

    /// Number of episodes that have aired so far (total for finished shows).
    public var airedEpisodeCount: Int? {
        if let next = nextAiringEpisode?.episode { return max(0, next - 1) }
        return episodes
    }
}

public struct AnimeEntryListData: Decodable, Sendable, Hashable {
    public let progress: Int?
    public let score: Double?
    public let status: String?
    public let repeatCount: Int?

    enum CodingKeys: String, CodingKey {
        case progress, score, status
        case repeatCount = "repeat"
    }
}

public struct LocalFile: Decodable, Sendable, Hashable {
    public let path: String
    public let name: String?
}

public struct EpisodeMetadata: Decodable, Sendable, Hashable {
    public let anidbId: Int?
    public let image: String?
    public let title: String?
    public let summary: String?
    public let overview: String?
    public let length: Int?
    public let airDate: String?
}

public struct AnimeEpisode: Decodable, Sendable, Identifiable, Hashable {
    /// Unique across shows: Continue Watching mixes episodes of many shows, and two shows on the same
    /// episode number must not share an identity.
    public var id: String { "\(baseAnime?.id ?? 0)-\(episodeNumber)-\(aniDBEpisode ?? "")-\(localFile?.path ?? "")" }
    public let type: String?
    public let displayTitle: String?
    public let episodeTitle: String?
    public let episodeNumber: Int
    public let progressNumber: Int?
    public let aniDBEpisode: String?
    public let absoluteEpisodeNumber: Int?
    public let localFile: LocalFile?
    public let isDownloaded: Bool?
    public let episodeMetadata: EpisodeMetadata?
    public let baseAnime: BaseAnime?

    /// Episode title without the number, or nil when the catalog only knows "Episode N".
    public var resolvedTitle: String? {
        for candidate in [episodeTitle, episodeMetadata?.title] {
            if let t = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        }
        return nil
    }

    /// "E5 · Winter Signal", or "Episode 5" when there is no title.
    public var numberedTitle: String {
        if let resolvedTitle { return "E\(episodeNumber) · \(resolvedTitle)" }
        return "Episode \(episodeNumber)"
    }

    public var synopsis: String? {
        for candidate in [episodeMetadata?.summary, episodeMetadata?.overview] {
            if let t = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        }
        return nil
    }

    public var thumbnailURL: String? {
        if let image = episodeMetadata?.image, !image.isEmpty { return image }
        return nil
    }
}

public struct LibraryCollectionEntry: Decodable, Sendable, Identifiable, Hashable {
    public var id: Int { mediaId }
    public let mediaId: Int
    public let media: BaseAnime?
    public let listData: AnimeEntryListData?
    /// When the viewer's list entry last changed. Only the AniList collection reports it.
    public var lastUpdated: Date? = nil

    enum CodingKeys: String, CodingKey { case mediaId, media, listData }
}

public struct LibraryCollectionList: Sendable {
    public let type: String?
    public let status: String?
    public let entries: [LibraryCollectionEntry]?
}

public struct AnimeEntry: Sendable {
    struct Related: Sendable {
        let anime: BaseAnime
        let relation: String

        var isSeason: Bool {
            (relation == "PREQUEL" || relation == "SEQUEL") && ["TV", "TV_SHORT", "ONA"].contains(anime.format)
        }
    }

    public let freshness: CatalogFreshness?
    public let mediaId: Int
    public let media: BaseAnime?
    public let listData: AnimeEntryListData?
    public let episodes: [AnimeEpisode]?
    public let nextEpisode: AnimeEpisode?
    let otherSeasons: [Related]
    let otherMedia: [Related]
}

// MARK: - Continuity & Progress

public struct ContinuityWatchHistoryItem: Codable, Sendable, Equatable {
    public let mediaId: Int
    public let episodeNumber: Int
    public let filepath: String?
    public let currentTime: Double
    public let duration: Double
    public let kind: String?
    public let timeUpdated: String?
}

public typealias ContinuityWatchHistory = [String: ContinuityWatchHistoryItem]
