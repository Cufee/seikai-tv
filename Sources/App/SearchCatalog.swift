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

public struct SearchCriteria: Equatable, Sendable {
    public var query: String
    public var genres: [String]
    public var sort: SearchSort

    public init(query: String = "", genres: [String] = [], sort: SearchSort = .popular) {
        self.query = query
        self.genres = genres
        self.sort = sort
    }

    public var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var hasQuery: Bool { !trimmedQuery.isEmpty }
    public var isActive: Bool { hasQuery || !genres.isEmpty }

    func request(page: Int = 1) -> BrowseRequest? {
        guard isActive else { return nil }
        return BrowseRequest(sort: sort, page: page, query: trimmedQuery, genres: genres)
    }
}

/// Search state and loaded pages survive pushing a show page and pressing Back.
@MainActor
@Observable
public final class SearchCatalog {
    nonisolated(unsafe) static var queryDebounce: Duration = .milliseconds(700)

    public private(set) var query = ""
    public private(set) var selectedGenres: [String] = []
    public private(set) var sort: SearchSort = .popular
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
    private var narrowingBase: (query: String, criteria: SearchCriteria, items: [BaseAnime])?
    private var activeTask: Task<Void, Never>?

    public init() {}

    public var criteria: SearchCriteria {
        SearchCriteria(query: query, genres: selectedGenres, sort: sort)
    }

    public var trimmedQuery: String { criteria.trimmedQuery }
    public var hasQuery: Bool { criteria.hasQuery }
    public var isFiltering: Bool { criteria.isActive }
    public var availableSorts: [SearchSort] { SearchSort.allCases }
    public var effectiveSort: SearchSort { sort }

    public var resultsHeading: String {
        let genreText = selectedGenres.joined(separator: " · ")
        if isLocalFallback {
            return "Local matches for “\(trimmedQuery)”" + (genreText.isEmpty ? "" : " in \(genreText)")
        }
        if hasQuery && !selectedGenres.isEmpty { return "“\(trimmedQuery)” in \(genreText)" }
        if hasQuery { return "Results for “\(trimmedQuery)”" }
        return genreText
    }

    public func setQuery(_ newQuery: String, using client: SeikaiClient) {
        let oldTrimmed = trimmedQuery
        query = newQuery
        guard trimmedQuery != oldTrimmed else { return }
        fetch(using: client, debounced: true)
    }

    public func toggleGenre(_ genre: String, using client: SeikaiClient) {
        guard AnimeGenre.all.contains(genre) else { return }
        if let index = selectedGenres.firstIndex(of: genre) {
            selectedGenres.remove(at: index)
        } else {
            selectedGenres = AnimeGenre.all.filter { $0 == genre || selectedGenres.contains($0) }
        }
        fetch(using: client)
    }

    public func setSort(_ newSort: SearchSort, using client: SeikaiClient) {
        guard !hasExplicitSort || newSort != sort || error != nil else { return }
        hasExplicitSort = true
        sort = newSort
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
        selectedGenres = []
        hasExplicitSort = false
        sort = .popular
        if includeQuery { query = "" }
        fetch(using: client)
    }

    public func reset() {
        query = ""
        selectedGenres = []
        clearResults()
    }

    public func waitForIdle() async {
        await activeTask?.value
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
    /// server order first, then add unseen local cards that match every genre.
    nonisolated static func narrowed(
        for criteria: SearchCriteria,
        base: (query: String, criteria: SearchCriteria, items: [BaseAnime])?,
        local: [BaseAnime]
    ) -> [BaseAnime]? {
        guard criteria.hasQuery else { return nil }
        let typed = criteria.trimmedQuery.lowercased()
        var pool: [BaseAnime] = []
        if let base, base.criteria.genres == criteria.genres, base.criteria.sort == criteria.sort,
           typed.hasPrefix(base.query), typed != base.query {
            pool = base.items
        }
        pool += local.filter { anime in
            criteria.genres.allSatisfy { (anime.genres ?? []).contains($0) }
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
        activeTask?.cancel()
        activeTask = nil
        narrowingBase = nil
        freshness = nil
        isLocalFallback = false
        hasExplicitSort = false
        sort = .popular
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
        error = nil
        loadMoreError = nil
        activeTask = Task { [weak self] in
            do {
                if debounced { try await Task.sleep(for: Self.queryDebounce) }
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
                        self.narrowingBase = (criteria.trimmedQuery.lowercased(), criteria, items)
                    }
                }
                self.currentPage = response.page
                self.hasNextPage = response.hasNext
            } catch {
                guard !Task.isCancelled, let self else { return }
                let message = SeikaiClientError.viewerMessage(for: error, host: client.host)
                if page == 1 {
                    self.results = []
                    self.isLocalFallback = false
                    self.freshness = nil
                    self.currentPage = 0
                    self.hasNextPage = false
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
