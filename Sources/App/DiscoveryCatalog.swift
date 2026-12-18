import Foundation
import Observation

/// An anime season: "Fall 2026".
public struct AnimeSeason: Hashable, Sendable {
    public enum Name: String, CaseIterable, Sendable, Identifiable {
        case winter = "WINTER", spring = "SPRING", summer = "SUMMER", fall = "FALL"
        public var id: String { rawValue }
        public var title: String { rawValue.capitalized }
    }

    public var name: Name
    public var year: Int

    public init(name: Name, year: Int) {
        self.name = name
        self.year = year
    }

    /// The season airing on a date: January–March is Winter, and so on.
    public init(containing date: Date) {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        year = parts.year ?? 2026
        name = Name.allCases[((parts.month ?? 1) - 1) / 3]
    }

    public var previous: AnimeSeason {
        name == .winter ? AnimeSeason(name: .fall, year: year - 1)
            : AnimeSeason(name: Name.allCases[Name.allCases.firstIndex(of: name)! - 1], year: year)
    }

    public var next: AnimeSeason {
        name == .fall ? AnimeSeason(name: .winter, year: year + 1)
            : AnimeSeason(name: Name.allCases[Name.allCases.firstIndex(of: name)! + 1], year: year)
    }

    public var title: String { "\(name.title) \(year)" }
}

/// The four ways into Discover, from newest to timeless.
public enum DiscoverCategory: String, CaseIterable, Identifiable, Sendable {
    case latest, trending, seasonal, allTime

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .latest: return "Now & Next"
        case .trending: return "Trending"
        case .seasonal: return "Seasonal"
        case .allTime: return "All-Time"
        }
    }

    /// The rows of the category, top to bottom. Every row belongs to exactly one category.
    public var kinds: [DiscoverShelfKind] {
        switch self {
        case .latest: return [.airing, .comingNext]
        case .trending: return [.trending, .anticipated]
        case .seasonal: return [.topOfSeason, .bestOfLastSeason]
        case .allTime: return [.topRated, .mostPopular, .movies]
        }
    }
}

/// Each curated row is a single Seikai browse page.
public enum DiscoverShelfKind: String, CaseIterable, Sendable {
    case airing, comingNext
    case trending, anticipated
    case topOfSeason, bestOfLastSeason
    case topRated, mostPopular, movies

    public func title(in season: AnimeSeason) -> String {
        switch self {
        case .comingNext: return "Coming in \(season.next.title)"
        case .trending: return "Trending Now"
        case .anticipated: return "Most Anticipated"
        case .airing: return "Airing This Season"
        case .topOfSeason: return "Top Rated This Season"
        case .bestOfLastSeason: return "Best of \(season.previous.title)"
        case .topRated: return "Highest Rated"
        case .mostPopular: return "Most Popular"
        case .movies: return "Popular Movies"
        }
    }

    /// What the list is and where its order comes from, in a few words beside the title.
    public var explanation: String {
        switch self {
        case .comingNext: return "Next season's most awaited shows"
        case .trending: return "The most activity on AniList right now"
        case .anticipated: return "Upcoming titles drawing the most attention"
        case .airing: return "This season's most followed shows"
        case .topOfSeason: return "This season's highest AniList scores"
        case .bestOfLastSeason: return "Last season's highest AniList scores"
        case .topRated: return "The highest AniList scores of all time"
        case .mostPopular: return "On more AniList lists than anything else"
        case .movies: return "The most popular anime films"
        }
    }

    /// minScore is inclusive; the charts use strictly above 70 and 80 respectively.
    func request(in season: AnimeSeason) -> BrowseRequest {
        switch self {
        case .comingNext:
            return BrowseRequest(sort: .popular, season: season.next, status: "NOT_YET_RELEASED")
        case .trending:
            return BrowseRequest(sort: .trending)
        case .anticipated:
            return BrowseRequest(sort: .trending, status: "NOT_YET_RELEASED")
        case .airing:
            return BrowseRequest(sort: .popular, season: season, status: "RELEASING")
        case .topOfSeason:
            return BrowseRequest(sort: .topRated, season: season, minScore: 71)
        case .bestOfLastSeason:
            return BrowseRequest(sort: .topRated, season: season.previous)
        case .topRated:
            return BrowseRequest(sort: .topRated, minScore: 81)
        case .mostPopular:
            return BrowseRequest(sort: .popular)
        case .movies:
            return BrowseRequest(sort: .popular, format: "MOVIE")
        }
    }

    /// Rows Home also shows; they load first.
    static let firstWave: [DiscoverShelfKind] = [.trending, .airing, .bestOfLastSeason]
}

public struct DiscoverShelf: Identifiable, Sendable {
    public let id: DiscoverShelfKind
    public let title: String
    public let items: [BaseAnime]
    /// The season the row was built for; its wording names this season, the one before or the next.
    public var season = AnimeSeason(containing: Date())
    public var freshness: CatalogFreshness?

    /// Trending is a chart, so its posters carry their position.
    public var isRanked: Bool { id == .trending }

    public var explanation: String { id.explanation }

    /// Positions count the list as shown, which leaves adult titles out.
    public func reason(forItemAt index: Int) -> String? {
        guard items.indices.contains(index) else { return nil }
        let rank = "#\(index + 1)"
        switch id {
        case .comingNext: return "\(rank) most awaited of \(season.next.title)"
        case .trending: return "\(rank) trending on AniList right now"
        case .anticipated: return "\(rank) trending among upcoming titles"
        case .airing: return "\(rank) most followed show airing this season"
        case .topOfSeason: return "\(rank) highest rated of \(season.title)"
        case .bestOfLastSeason: return "\(rank) highest rated of \(season.previous.title)"
        case .topRated: return "\(rank) highest rated of all time"
        case .mostPopular: return "\(rank) most popular of all time"
        case .movies: return "\(rank) most popular movie of all time"
        }
    }
}

/// Everything Discover shows, and the discovery rows of Home. Loaded once in the background after the
/// library, then kept: opening Discover never waits on the network.
@MainActor
@Observable
public final class DiscoveryCatalog {
    public private(set) var season = AnimeSeason(containing: Date())
    /// Loaded rows in display order. Rows that came back empty or failed are left out.
    public private(set) var shelves: [DiscoverShelf] = []
    public var freshness: CatalogFreshness? {
        shelves.reduce(nil) { CatalogFreshness.oldest($0, $1.freshness) }
    }
    /// `.loaded` once any row is in; the rest follow without changing it. `.failed` only when every
    /// row has been asked for and none came back.
    public private(set) var phase: LoadPhase = .idle
    /// Rows whose last request failed, with what to tell the viewer. A failed row is asked for again;
    /// a failure is never remembered as "this list is empty".
    public private(set) var failures: [DiscoverShelfKind: String] = [:]
    /// Rows being asked for right now.
    public private(set) var pending: Set<DiscoverShelfKind> = []

    // Seasonal archive
    public private(set) var archive: [AnimeSeason: [BaseAnime]] = [:]
    public private(set) var archiveFreshness: [AnimeSeason: CatalogFreshness] = [:]
    public private(set) var archiveLoading: Set<AnimeSeason> = []
    public private(set) var archiveFailure: [AnimeSeason: String] = [:]
    // A shelf refresh does not invalidate the seasonal archive. Signing out does.
    private var accountGeneration = 0

    private var loaded: [DiscoverShelfKind: DiscoverShelf] = [:]
    private var loadedAt: Date?
    private var firstWave: Task<Void, Never>?
    private var fullLoad: Task<Void, Never>?
    private var reloads: [DiscoverCategory: Task<Void, Never>] = [:]
    private var retries: Task<Void, Never>?
    private var homeOnly = false
    private var retryHomeOnly = false

    /// How long loaded rows are shown before they are fetched again.
    static let maxAge: TimeInterval = 30 * 60
    /// Waits before each automatic retry of the rows that failed. Short at first, for a dropped
    /// request; longer after, for a server that is waiting out AniList's rate limit.
    nonisolated(unsafe) static var retryDelays: [Duration] = [.seconds(3), .seconds(10), .seconds(30)]

    public init() {}

    public func shelf(_ kind: DiscoverShelfKind) -> DiscoverShelf? { loaded[kind] }

    public var trending: [BaseAnime] { loaded[.trending]?.items ?? [] }

    /// The loaded rows of one category, in its order.
    public func shelves(in category: DiscoverCategory) -> [DiscoverShelf] {
        category.kinds.compactMap { loaded[$0] }
    }

    /// True while rows of the category may still arrive.
    public func isLoading(_ category: DiscoverCategory) -> Bool {
        phase == .loading || phase == .idle || category.kinds.contains(where: pending.contains)
    }

    /// Why the category has rows missing, when a request for one of them failed.
    public func failure(in category: DiscoverCategory) -> String? {
        category.kinds.lazy.compactMap { self.failures[$0] }.first
    }

    /// Starts loading unless fresh rows are already here. Returns at once. With fresh rows, any row
    /// that failed earlier is asked for again.
    public func load(using client: SeikaiClient, now: Date = Date(), force: Bool = false, homeOnly: Bool = false) {
        let season = AnimeSeason(containing: now)
        // Retry only visible shelves, even when all cached Discover pages are fresh.
        retryHomeOnly = homeOnly
        if homeOnly, !self.homeOnly, !pending.isEmpty { pause() }
        // Opening Discover during a Home refresh promotes that same load, without repeating the first wave.
        if fullLoad != nil, !force, self.season == season {
            if !homeOnly { self.homeOnly = false }
            return
        }
        let fresh = !force && !shelves.isEmpty && self.season == season
            && loadedAt.map { now.timeIntervalSince($0) < Self.maxAge } == true
        if fresh && (homeOnly || !self.homeOnly) {
            retryFailures(using: client, now: now)
            return
        }
        cancelShelfLoads()
        self.season = season
        // Rows already on screen stay there while fresher ones load.
        if shelves.isEmpty { phase = .loading }
        self.homeOnly = homeOnly
        let firstKinds = fresh ? [] : DiscoverShelfKind.firstWave
        let remaining = DiscoverShelfKind.allCases.filter { !DiscoverShelfKind.firstWave.contains($0) }
        pending = Set(firstKinds + remaining)

        let first = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.fetch(firstKinds, client: client, refreshedAt: now, stagger: false)
        }
        firstWave = first

        fullLoad = Task { [weak self] in
            await first.value
            guard let self, !Task.isCancelled else { return }
            if self.homeOnly {
                self.pending.subtract(remaining)
            } else {
                await self.fetch(remaining, client: client, refreshedAt: fresh ? nil : now)
                guard !Task.isCancelled else { return }
            }
            self.fullLoad = nil
            self.settlePhase()
            self.scheduleRetries(using: client)
        }
    }

    /// Asks again, now, for the rows whose last request failed. Does nothing while an earlier round
    /// of retries is still running, so repeated calls never pile up requests.
    public func retryFailures(using client: SeikaiClient, now: Date = Date()) {
        guard !failures.isEmpty, retries == nil, fullLoad == nil else { return }
        scheduleRetries(using: client, immediately: true)
    }

    /// Asks again, now, for every row of the category that is not on screen or whose last request
    /// failed (a refresh that failed keeps the older row on screen), unless already being asked for.
    public func reload(_ category: DiscoverCategory, using client: SeikaiClient) {
        guard fullLoad == nil, reloads[category] == nil else { return }
        let kinds = category.kinds.filter { (loaded[$0] == nil || failures[$0] != nil) && !pending.contains($0) }
        guard !kinds.isEmpty else { return }
        pending.formUnion(kinds)
        reloads[category] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.fetch(kinds, client: client)
            guard !Task.isCancelled else { return }
            self.reloads[category] = nil
            self.settlePhase()
        }
    }

    private func scheduleRetries(using client: SeikaiClient, immediately: Bool = false) {
        retries?.cancel()
        guard !failures.isEmpty else {
            retries = nil
            return
        }
        retries = Task { [weak self] in
            for delay in (immediately ? [.zero] : []) + Self.retryDelays {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let requested = self.retryHomeOnly ? DiscoverShelfKind.firstWave : DiscoverShelfKind.allCases
                let kinds = requested.filter { self.failures[$0] != nil && !self.pending.contains($0) }
                if self.failures.isEmpty { break }
                guard !kinds.isEmpty else { continue }
                self.pending.formUnion(kinds)
                await self.fetch(kinds, client: client)
                guard !Task.isCancelled else { return }
                self.settlePhase()
            }
            guard !Task.isCancelled, let self else { return }
            // Out of automatic tries; the next visit or refresh starts another round.
            self.retries = nil
        }
    }

    /// Once every row has answered: loaded if anything is here, otherwise failed with the reason.
    private func settlePhase() {
        guard pending.isEmpty else { return }
        if !shelves.isEmpty {
            phase = .loaded
        } else {
            let reason = DiscoverShelfKind.allCases.lazy.compactMap { self.failures[$0] }.first
            phase = .failed(reason ?? "Seikai didn't return any titles. Try again in a moment.")
        }
    }

    /// Waits for the rows Home needs (or for their failure).
    public func waitForFirstShelves() async {
        await firstWave?.value
    }

    func pause() {
        cancelShelfLoads()
        if !pending.isDisjoint(with: DiscoverShelfKind.firstWave) { loadedAt = nil }
        if !pending.isEmpty { homeOnly = true }
        pending = []
    }

    private func cancelShelfLoads() {
        firstWave?.cancel()
        firstWave = nil
        fullLoad?.cancel()
        fullLoad = nil
        for reload in reloads.values { reload.cancel() }
        reloads = [:]
        retries?.cancel()
        retries = nil
    }

    public func reset() {
        accountGeneration += 1
        cancelShelfLoads()
        loaded = [:]
        shelves = []
        phase = .idle
        failures = [:]
        pending = []
        loadedAt = nil
        archive = [:]
        archiveFreshness = [:]
        archiveLoading = []
        archiveFailure = [:]
    }

    /// Structured children carry cancellation through stagger delays and catalog reads.
    /// Publish each row directly: optimized Swift 6.4 miscompiles group results that pair
    /// a DiscoverShelfKind with its response, giving every result the first enum case.
    private func fetch(
        _ kinds: [DiscoverShelfKind], client: SeikaiClient, refreshedAt: Date? = nil, stagger: Bool = true
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, kind) in kinds.enumerated() {
                group.addTask {
                    if stagger && index > 0 {
                        do { try await Task.sleep(for: .milliseconds(400 * index)) } catch { return }
                    }
                    await self.fetchRow(kind, client: client, refreshedAt: refreshedAt)
                }
            }
        }
    }

    private func fetchRow(_ kind: DiscoverShelfKind, client: SeikaiClient, refreshedAt: Date?) async {
        guard !Task.isCancelled else { return }
        do {
            let page = try await client.browse(kind.request(in: season))
            guard !Task.isCancelled else { return }
            pending.remove(kind)
            failures[kind] = nil
            loaded[kind] = page.items.isEmpty ? nil : DiscoverShelf(
                id: kind, title: kind.title(in: season), items: page.items, season: season, freshness: page.freshness
            )
            shelves = DiscoverShelfKind.allCases.compactMap { loaded[$0] }
            if !shelves.isEmpty {
                loadedAt = refreshedAt ?? loadedAt ?? Date()
                phase = .loaded
            }

            // Keep artwork requests on the same account's pipeline across suspension.
            let pipeline = ImagePipeline.shared
            let posters = page.items.prefix(7).compactMap { $0.coverImage?.best.flatMap(URL.init(string:)) }
            let banner = shelves.first?.items.first.flatMap { ($0.bannerImage ?? $0.coverImage?.best).flatMap(URL.init(string:)) }
            await pipeline.prefetch(urls: posters, maxPixelSize: ArtworkSize.poster)
            if !Task.isCancelled, let banner {
                await pipeline.prefetch(urls: [banner], maxPixelSize: ArtworkSize.backdrop)
            }
        } catch {
            guard !Task.isCancelled else { return }
            pending.remove(kind)
            // A failed refresh keeps the previous shelf visible for a retry.
            failures[kind] = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
    }

    // MARK: Seasonal archive

    /// Loads one season of the archive, most popular first. A season that is already loaded returns at once.
    public func loadArchive(_ season: AnimeSeason, using client: SeikaiClient) async {
        guard !Task.isCancelled, archive[season] == nil, !archiveLoading.contains(season) else { return }
        let account = accountGeneration
        archiveLoading.insert(season)
        // The failure stays up while asking again, so focus keeps its place on Try Again.
        defer {
            if account == accountGeneration { archiveLoading.remove(season) }
        }
        do {
            let request = BrowseRequest(sort: .popular, season: season)
            let page = try await client.browse(request)
            guard account == accountGeneration, !Task.isCancelled else { return }
            archive[season] = page.items
            archiveFreshness[season] = page.freshness
            archiveFailure[season] = nil
        } catch {
            guard account == accountGeneration, !Task.isCancelled else { return }
            archiveFailure[season] = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
    }
}
