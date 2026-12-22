import Foundation
import Observation

/// The genres accepted by /v1/browse, in TV strip order.
public enum AnimeGenre {
    public static let all: [String] = [
        "Action", "Adventure", "Comedy", "Drama", "Fantasy", "Horror", "Mahou Shoujo", "Mecha",
        "Music", "Mystery", "Psychological", "Romance", "Sci-Fi", "Slice of Life", "Sports",
        "Supernatural", "Thriller", "Ecchi",
    ]
}

/// Only orders supported across pages by the catalog.
public enum SearchSort: String, CaseIterable, Identifiable, Sendable {
    case popular, topRated, trending

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .popular: return "Most Popular"
        case .topRated: return "Highest Rated"
        case .trending: return "Trending"
        }
    }

    var apiSort: String {
        switch self {
        case .popular: return "popularity"
        case .topRated: return "score"
        case .trending: return "trending"
        }
    }
}

struct SearchFilters: Equatable, Sendable {
    static let formats = [("TV", "TV"), ("TV_SHORT", "TV Short"), ("MOVIE", "Movie"), ("SPECIAL", "Special"),
                          ("OVA", "OVA"), ("ONA", "ONA"), ("MUSIC", "Music")]
    static let statuses = [("FINISHED", "Finished"), ("RELEASING", "Airing"), ("NOT_YET_RELEASED", "Upcoming"),
                           ("HIATUS", "On Hiatus"), ("CANCELLED", "Cancelled")]

    var format: String?
    var status: String?
    var season: AnimeSeason.Name?
    var year: Int?
    var minScore: Int?

    var labels: [String] {
        [Self.formats.first { $0.0 == format }?.1, Self.statuses.first { $0.0 == status }?.1,
         season?.title, year.map(String.init), minScore.map { "Score \($0)+" }].compactMap { $0 }
    }

    func matches(_ anime: BaseAnime) -> Bool {
        if let format, anime.format != format { return false }
        if let status, anime.status != status { return false }
        if let season, anime.season != season.rawValue { return false }
        if let year, anime.seasonYear != year { return false }
        if let minScore, (anime.meanScore ?? 0) < minScore { return false }
        return true
    }
}

public struct SearchCriteria: Equatable, Sendable {
    public var query: String
    public var genres: [String]
    public var sort: SearchSort
    var filters = SearchFilters()

    public init(query: String = "", genres: [String] = [], sort: SearchSort = .popular) {
        self.query = query
        self.genres = genres
        self.sort = sort
    }

    public var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var hasQuery: Bool { !trimmedQuery.isEmpty }
    public var isActive: Bool { hasQuery || !genres.isEmpty || filters != SearchFilters() }

    func request(page: Int = 1) -> BrowseRequest? {
        guard isActive else { return nil }
        return BrowseRequest(sort: sort, page: page, query: trimmedQuery, genres: genres,
                             season: filters.season, year: filters.year, status: filters.status,
                             format: filters.format, minScore: filters.minScore)
    }
}

/// Search state and loaded pages survive pushing a show page and pressing Back.
@MainActor
@Observable
public final class SearchCatalog {
    public private(set) var criteria = SearchCriteria()
    public private(set) var hasExplicitSort = false
    public private(set) var results: [BaseAnime] = []
    public private(set) var freshness: CatalogFreshness?
    public private(set) var isLocalFallback = false
    public private(set) var currentPage = 0
    public private(set) var hasNextPage = false
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var error: String?
    public private(set) var loadMoreError: String?

    /// Library, Continue Watching, and Discover cards the app already has.
    public var localTitles: () -> [BaseAnime] = { [] }
    private var narrowingBase: (criteria: SearchCriteria, items: [BaseAnime])?
    private var activeTask: Task<Void, Never>?

    public init() {}

    public var query: String { criteria.query }
    public var selectedGenres: [String] { criteria.genres }
    public var sort: SearchSort { criteria.sort }
    public var trimmedQuery: String { criteria.trimmedQuery }
    public var hasQuery: Bool { criteria.hasQuery }
    public var isFiltering: Bool { criteria.isActive }
    public var availableSorts: [SearchSort] { SearchSort.allCases }
    public var effectiveSort: SearchSort { sort }

    public var resultsHeading: String {
        let filters = (selectedGenres + criteria.filters.labels).joined(separator: " · ")
        if isLocalFallback {
            return "Local matches for “\(trimmedQuery)”" + (filters.isEmpty ? "" : " in \(filters)")
        }
        if hasQuery && !filters.isEmpty { return "“\(trimmedQuery)” in \(filters)" }
        if hasQuery { return "Results for “\(trimmedQuery)”" }
        return filters
    }

    public func setQuery(_ newQuery: String, using client: SeikaiClient) {
        let oldTrimmed = trimmedQuery
        criteria.query = newQuery
        guard trimmedQuery != oldTrimmed else { return }
        fetch(using: client, debounced: true)
    }

    public func toggleGenre(_ genre: String, using client: SeikaiClient) {
        guard AnimeGenre.all.contains(genre) else { return }
        if let index = selectedGenres.firstIndex(of: genre) {
            criteria.genres.remove(at: index)
        } else {
            criteria.genres = AnimeGenre.all.filter { $0 == genre || selectedGenres.contains($0) }
        }
        fetch(using: client)
    }

    func setFilters(_ filters: SearchFilters, using client: SeikaiClient) {
        guard filters != criteria.filters else { return }
        criteria.filters = filters
        fetch(using: client)
    }

    public func setSort(_ newSort: SearchSort, using client: SeikaiClient) {
        guard !hasExplicitSort || newSort != sort || error != nil else { return }
        hasExplicitSort = true
        criteria.sort = newSort
        if isFiltering { fetch(using: client) }
    }

    public func loadMore(using client: SeikaiClient) {
        guard isFiltering, hasNextPage, !isLoading, !isLoadingMore else { return }
        fetch(using: client, page: currentPage + 1)
    }

    public func retry(using client: SeikaiClient) {
        if loadMoreError != nil {
            loadMore(using: client)
        } else if isFiltering {
            fetch(using: client)
        }
    }

    public func clearFilters(includeQuery: Bool = true, using client: SeikaiClient) {
        if includeQuery { return reset() }
        criteria.genres = []
        criteria.filters = SearchFilters()
        fetch(using: client)
    }

    public func reset() {
        criteria = SearchCriteria()
        clearResults()
    }

    func pause() {
        activeTask?.cancel()
        activeTask = nil
    }

    func resume(using client: SeikaiClient) {
        guard activeTask == nil, isLoading || isLoadingMore else { return }
        fetch(using: client, page: isLoadingMore ? currentPage + 1 : 1)
    }

    /// AniList may return no results for a partial word. Narrow the last matching
    /// server order first, then add unseen local cards that match every filter.
    nonisolated static func narrowed(
        for criteria: SearchCriteria,
        base: (criteria: SearchCriteria, items: [BaseAnime])?,
        local: [BaseAnime]
    ) -> [BaseAnime]? {
        guard criteria.hasQuery else { return nil }
        let typed = criteria.trimmedQuery.lowercased()
        var pool: [BaseAnime] = []
        if let base, base.criteria.genres == criteria.genres, base.criteria.sort == criteria.sort,
           base.criteria.filters == criteria.filters {
            let previous = base.criteria.trimmedQuery.lowercased()
            if typed.hasPrefix(previous), typed != previous { pool = base.items }
        }
        pool += local.filter { anime in
            criteria.filters.matches(anime) && criteria.genres.allSatisfy { (anime.genres ?? []).contains($0) }
        }
        var seen = Set<Int>()
        let matches = pool.filter { anime in
            anime.isAdult != true && title(of: anime, matchesTyped: typed) && seen.insert(anime.id).inserted
        }
        return matches.isEmpty ? nil : matches
    }

    nonisolated static func title(of anime: BaseAnime, matchesTyped typed: String) -> Bool {
        let titles = [anime.title?.english, anime.title?.romaji, anime.title?.userPreferred, anime.title?.native]
            .compactMap { $0 } + (anime.synonyms ?? [])
        return titles.contains { title in
            let lower = title.lowercased()
            var search = lower.startIndex..<lower.endIndex
            while let range = lower.range(of: typed, range: search) {
                if range.lowerBound == lower.startIndex || !lower[lower.index(before: range.lowerBound)].isLetter {
                    return true
                }
                search = lower.index(after: range.lowerBound)..<lower.endIndex
            }
            return false
        }
    }

    private func clearResults() {
        pause()
        narrowingBase = nil
        freshness = nil
        isLocalFallback = false
        hasExplicitSort = false
        criteria.sort = .popular
        results = []
        currentPage = 0
        hasNextPage = false
        isLoading = false
        isLoadingMore = false
        error = nil
        loadMoreError = nil
    }

    private func fetch(using client: SeikaiClient, page: Int = 1, debounced: Bool = false) {
        guard let request = criteria.request(page: page) else {
            clearResults()
            return
        }
        activeTask?.cancel()
        isLoading = page == 1
        isLoadingMore = page > 1
        if page == 1 {
            // Keep the dimmed grid while typing, but never offer cards from a different filter.
            if !debounced { results = [] }
            isLocalFallback = false
            freshness = nil
            currentPage = 0
            hasNextPage = false
        }
        error = nil
        loadMoreError = nil
        activeTask = Task { [weak self] in
            do {
                if debounced { try await Task.sleep(for: .milliseconds(700)) }
                try Task.checkCancellation()
                let response = try await client.browse(request)
                guard !Task.isCancelled, let self else { return }
                var items = page == 1 ? [] : self.results
                var seen = Set(items.map(\.id))
                items.append(contentsOf: response.items.filter { seen.insert($0.id).inserted })
                let criteria = self.criteria
                // Explicit sorts can narrow prior server results, but local cards have no rank.
                if page == 1, items.isEmpty, !response.hasNext, criteria.hasQuery,
                   let narrowed = Self.narrowed(for: criteria, base: self.narrowingBase,
                                                local: self.hasExplicitSort ? [] : self.localTitles()) {
                    self.results = narrowed
                    self.isLocalFallback = true
                    self.freshness = nil
                } else {
                    self.results = items
                    self.isLocalFallback = false
                    self.freshness = CatalogFreshness.oldest(page == 1 ? nil : self.freshness, response.freshness)
                    if criteria.hasQuery, !items.isEmpty {
                        self.narrowingBase = (criteria, items)
                    }
                }
                self.currentPage = response.page
                self.hasNextPage = response.hasNext
            } catch {
                guard !Task.isCancelled, let self else { return }
                let message = SeikaiClientError.viewerMessage(for: error, host: client.host)
                if page == 1 {
                    self.results = []
                    self.error = message
                } else {
                    self.loadMoreError = message
                }
            }
            self?.isLoading = false
            self?.isLoadingMore = false
        }
    }
}
