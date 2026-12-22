import Synchronization
import Foundation
import XCTest
@testable import Seikai

final class CatalogTests: XCTestCase {
    private let client = SeikaiClient()
    private let show = #"{"id":"7","title":"Seven","cover":"/v1/covers/7","banner":"/v1/banners/7","year":2026,"format":"TV","status":"RELEASING","score":84,"genres":["Drama"]}"#
    private let other = #"{"id":"12","title":"Another","cover":"","year":0,"format":"MOVIE","status":"FINISHED","score":0,"genres":[]}"#

    func testHomeUsesLatestSavePerShowInServerOrderIncludingOffList() throws {
        let json = """
        {"library":[{"show":\(show),"status":"planned"}],"recent":[
            {"show":\(other),"episodeId":"12:1","positionMs":14500,"durationMs":125250,"completed":false},
            {"show":\(show),"episodeId":"7:2","positionMs":87000,"durationMs":100000,"completed":true},
            {"show":\(show),"episodeId":"7:8","positionMs":99000,"durationMs":100000,"completed":true}
        ]}
        """
        let home = try JSONDecoder().decode(CatalogHome.self, from: Data(json.utf8))
        let snapshot = try LibrarySnapshot(home: home, artwork: client.artwork)
        XCTAssertEqual(snapshot.continueWatching.compactMap { $0.baseAnime?.id }, [12, 7])
        XCTAssertEqual(snapshot.continueWatching.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(snapshot.continueWatching.first?.thumbnailURL, client.artwork("/v1/thumbnails/12:1/saved")?.absoluteString)
        XCTAssertEqual(snapshot.continuity["7"]?.episodeNumber, 2)
        XCTAssertEqual(snapshot.continuity["12"]?.currentTime, 14.5)
        XCTAssertEqual(snapshot.continuity["12"]?.duration, 125.25)
        XCTAssertTrue(snapshot.isCompleted(mediaId: 7, episodeNumber: 8))
        XCTAssertNil(snapshot.entry(for: 12))
        XCTAssertEqual(snapshot.entry(for: 7)?.listData?.status, "PLANNING")
        XCTAssertEqual(snapshot.lists.compactMap(\.status), ["PLANNING"])
    }

    func testContinueWatchingRemovalKeepsHistoryAcrossRefreshAndUndoOnlyRestoresItsCard() throws {
        let saves = """
        [{"show":\(show),"episodeId":"7:2","positionMs":25000,"durationMs":100000,"completed":false},
         {"show":\(show),"episodeId":"7:1","positionMs":99000,"durationMs":100000,"completed":true},
         {"show":\(other),"episodeId":"12:1","positionMs":10000,"durationMs":100000,"completed":false}]
        """
        let recent = try JSONDecoder().decode([CatalogHome.Save].self, from: Data(saves.utf8))
        let home = CatalogHome(library: [.init(show: recent[0].show, status: .watching)], recent: recent)
        var snapshot = try LibrarySnapshot(home: home, artwork: client.artwork)
        let first = try XCTUnwrap(snapshot.continueWatching.first)
        snapshot.setContinueWatchingHidden(true, episode: first, at: 0)
        XCTAssertEqual(snapshot.continueWatching.compactMap { $0.baseAnime?.id }, [12])
        XCTAssertEqual(snapshot.entry(for: 7)?.listData?.status, "CURRENT")

        var refreshed = try LibrarySnapshot(home: .init(library: [], recent: [recent[2]]), artwork: client.artwork)
        refreshed.retainHistory(from: snapshot, read: 1)
        XCTAssertEqual(refreshed.continuity["7"]?.currentTime, 25)
        XCTAssertEqual(refreshed.episodeHistory["7:1"]?.currentTime, 99)
        XCTAssertTrue(refreshed.isCompleted(mediaId: 7, episodeNumber: 1))
        XCTAssertEqual(refreshed.continueWatching.compactMap { $0.baseAnime?.id }, [12])
        refreshed.setContinueWatchingHidden(false, episode: first, at: 0)
        XCTAssertEqual(refreshed.continueWatching.compactMap { $0.baseAnime?.id }, [7, 12])
        XCTAssertNil(refreshed.entry(for: 7), "Undo must not roll back an unrelated list edit")
    }

    func testOnlyNewerVisibleHomeProgressSupersedesTheViewerRecommendation() throws {
        let card = try JSONDecoder().decode(CatalogShow.self, from: Data(show.utf8))
        let media = try card.media(artwork: client.artwork)
        let episodes = [1, 4].map { AnimeEpisode(media: media, number: $0) }
        var opened = LibrarySnapshot.empty
        let viewer = CatalogViewer(showId: "7", episodeCount: 2, progress: [
            "7:1": .init(positionMs: 99000, durationMs: 100000, completed: true)
        ], episodeId: "7:4", action: "next")
        XCTAssertFalse(viewer.matches([episodes[0], AnimeEpisode(media: media, number: 2)]))
        XCTAssertFalse(viewer.matches(episodes + [AnimeEpisode(media: media, number: 5)]))
        XCTAssertTrue(viewer.matches(episodes))
        opened.applyViewer(viewer, for: 7, episodes: episodes, homeRead: 3)
        let home = CatalogHome(library: [], recent: [
            .init(show: card, episodeId: "7:1", positionMs: 20000, durationMs: 100000, completed: true)
        ])
        var stale = try LibrarySnapshot(home: home, artwork: client.artwork)
        stale.retainHistory(from: opened, read: 3)
        XCTAssertEqual(stale.viewerTargets[7]?.number, 4)
        XCTAssertEqual(stale.episodeHistory["7:1"]?.currentTime, 99)
        var fresh = try LibrarySnapshot(home: home, artwork: client.artwork)
        fresh.retainHistory(from: stale, read: 4)
        XCTAssertNil(fresh.viewerTargets[7])
        XCTAssertEqual(fresh.continuity["7"]?.currentTime, 20)
    }

    func testFinishedSaveDoesNotResurfaceAnOlderEpisodeOrGuessTheNextOne() throws {
        let json = """
        {"library":[],"recent":[
            {"show":\(show),"episodeId":"7:3","positionMs":90000,"durationMs":100000,"completed":true},
            {"show":\(show),"episodeId":"7:2","positionMs":10000,"durationMs":100000,"completed":false}
        ]}
        """
        let home = try JSONDecoder().decode(CatalogHome.self, from: Data(json.utf8))
        let snapshot = try LibrarySnapshot(home: home, artwork: client.artwork)
        XCTAssertTrue(snapshot.continueWatching.isEmpty)
        XCTAssertEqual(snapshot.continuity["7"]?.episodeNumber, 3)
        XCTAssertEqual(snapshot.episodeHistory["7:2"]?.currentTime, 10)
    }

    func testReleaseOriginUsesOnlyDeclaredSourceMetadata() throws {
        let json = """
        [{"id":"1","title":"Torrent 1080p"},
         {"id":"2","title":"Archive","kind":"local"},
         {"id":"3","title":"Curated","kind":"torrent"},
         {"id":"4","title":"Feed","kind":"torrent","provider":"AnimeTosho"},
         {"id":"5","title":"Next","kind":"other","provider":"AnimeTosho"}]
        """
        let releases = try JSONDecoder().decode([Release].self, from: Data(json.utf8))
        XCTAssertEqual(releases.map(\.originLabel), [nil, "Local", "Torrent", "Torrent · AnimeTosho", nil])
    }

    func testOnlyWritableStatusesRoundTrip() {
        let statuses = ["CURRENT": "watching", "PLANNING": "planned", "COMPLETED": "completed", "DROPPED": "dropped"]
        for (view, wire) in statuses {
            XCTAssertEqual(CatalogListStatus(viewStatus: view)?.rawValue, wire)
            XCTAssertEqual(CatalogListStatus(rawValue: wire)?.viewStatus, view)
        }
        XCTAssertNil(CatalogListStatus(viewStatus: "PAUSED"))
    }

    func testBrowsePageMapsCachedCardsWithoutInventingAiringData() throws {
        let json = """
        {"items":[\(show),\(other)],"page":3,"hasNext":true,"stale":true,"asOf":"2026-11-01T00:00:00Z"}
        """
        let page = try JSONDecoder().decode(CatalogPage.self, from: Data(json.utf8))
        let cards = try page.items.map { try $0.media(artwork: client.artwork) }
        XCTAssertEqual(page.page, 3)
        XCTAssertTrue(page.hasNext)
        XCTAssertEqual(page.freshness?.stale, true)
        XCTAssertEqual(page.freshness?.asOf, try Date("2026-11-01T00:00:00Z", strategy: .iso8601))
        let newer = CatalogFreshness(stale: false, asOf: "2026-11-02T00:00:00Z")
        XCTAssertEqual(CatalogFreshness.oldest(page.freshness, newer), page.freshness)
        XCTAssertEqual(cards.map(\.id), [7, 12])
        XCTAssertEqual(cards.first?.displayTitle, "Seven")
        XCTAssertEqual(cards.first?.seasonYear, 2026)
        XCTAssertEqual(cards.first?.meanScore, 84)
        XCTAssertEqual(cards.first?.coverImage?.best, client.artwork("/v1/covers/7")?.absoluteString)
        XCTAssertEqual(cards.first?.bannerImage, client.artwork("/v1/banners/7")?.absoluteString)
        XCTAssertNil(cards.first?.nextAiringEpisode)
        XCTAssertNil(cards.last?.meanScore)
        XCTAssertNil(cards.last?.seasonYear)
        XCTAssertEqual(cards.last?.coverImage?.best, client.artwork("/v1/covers/12")?.absoluteString)
        XCTAssertEqual(cards.last?.bannerImage, client.artwork("/v1/banners/12")?.absoluteString)
    }

    func testDetailKeepsReleasedQueueAndEpisodeThumbnailWithoutASeriesTotal() throws {
        let json = """
        {"show":{\(show.dropFirst().dropLast()),"description":"Plain text."},"episodes":[
            {"id":"7:1","number":1,"title":"Episode 1"},
            {"id":"7:2","number":2,"title":"Episode 2","thumbnail":"/v1/thumbnails/7:2"}
        ],"stale":false,"asOf":"2026-11-01T08:00:00.125000+08:00"}
        """
        let detail = try JSONDecoder().decode(CatalogDetail.self, from: Data(json.utf8))
        let (entry, episodes) = try detail.entry(for: 7, artwork: client.artwork)
        XCTAssertEqual(detail.freshness?.stale, false)
        XCTAssertEqual(detail.freshness?.asOf, try Date("2026-11-01T00:00:00Z", strategy: .iso8601).addingTimeInterval(0.125))
        XCTAssertEqual(entry.media?.description, "Plain text.")
        XCTAssertNil(entry.media?.episodes)
        XCTAssertEqual(entry.episodes, episodes)
        XCTAssertEqual(episodes.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(episodes.first?.baseAnime?.id, 7)
        XCTAssertEqual(episodes.first?.numberedTitle, "Episode 1")
        XCTAssertEqual(episodes.first?.thumbnailURL, client.artwork("/v1/thumbnails/7:1")?.absoluteString)
        XCTAssertEqual(episodes.last?.thumbnailURL, client.artwork("/v1/thumbnails/7:2")?.absoluteString)
        XCTAssertThrowsError(try detail.entry(for: 12, artwork: client.artwork))
    }

    func testRelatedTitlesGroupByRelationAndFormatWithoutChangingTheEpisodeQueue() throws {
        let json = """
        {"show":\(show),"episodes":[{"id":"7:1","number":1,"title":"Episode 1"}],"related":[
            {"relation":"SEQUEL","show":\(other)},
            {"relation":"SEQUEL","show":{"id":"9","title":"Next","year":2027,"format":"ONA","status":"NOT_YET_RELEASED","score":0}},
            {"relation":"PREQUEL","show":{"id":"6","title":"First","year":2024,"format":"TV_SHORT","status":"FINISHED","score":0}},
            {"relation":"SPIN_OFF","show":{"id":"8","title":"Side","year":2025,"format":"TV","status":"FINISHED","score":0}},
            {"relation":"PARENT","show":\(show)},
            {"relation":"OTHER","show":\(other)}
        ]}
        """
        let detail = try JSONDecoder().decode(CatalogDetail.self, from: Data(json.utf8))
        let (entry, episodes) = try detail.entry(for: 7, artwork: client.artwork)
        XCTAssertEqual(entry.otherSeasons.map(\.anime.id), [6, 9])
        XCTAssertEqual(entry.otherMedia.map(\.anime.id), [8, 12])
        XCTAssertEqual(entry.otherMedia.last?.relation, "SEQUEL")
        XCTAssertEqual(entry.otherMedia.last?.anime.coverImage?.best, client.artwork("/v1/covers/12")?.absoluteString)
        XCTAssertEqual(episodes.compactMap { $0.baseAnime?.id }, [7])
    }

    func testPartialWordFallbackDeduplicatesAcrossPriorResultsAndLocalTitles() throws {
        let json = """
        [{"id":1,"title":{"userPreferred":"Seven"},"genres":["Drama"]},
         {"id":2,"title":{"userPreferred":"The Seventh"},"genres":["Drama"]},
         {"id":3,"title":{"userPreferred":"Seven Days"},"genres":["Comedy"]}]
        """
        let items = try JSONDecoder().decode([BaseAnime].self, from: Data(json.utf8))
        let base = (SearchCriteria(query: " SE ", genres: ["Drama"]), [items[1]])
        let matches = SearchCatalog.narrowed(for: SearchCriteria(query: "Sev", genres: ["Drama"]),
                                             base: base, local: items)
        XCTAssertEqual(matches?.map(\.id), [2, 1], "The server order wins over local copies")
        XCTAssertNil(SearchCatalog.narrowed(for: SearchCriteria(query: "eve"), base: nil, local: items))
        XCTAssertNil(SearchCatalog.narrowed(for: SearchCriteria(query: "sev", genres: ["Drama"], sort: .trending),
                                             base: base, local: []))
    }

    func testSearchUsesRepeatedGenresAndOnlySupportedSorts() throws {
        XCTAssertNil(SearchCriteria(query: " ").request())
        XCTAssertEqual(SearchSort.allCases.map(\.apiSort), ["popularity", "score", "trending"])
        let search = SearchCriteria(query: "  A & B  ", genres: ["Drama", "Slice of Life"], sort: .topRated)
        let items = try XCTUnwrap(search.request(page: 2)).queryItems
        XCTAssertEqual(items, [URLQueryItem(name: "sort", value: "score"), URLQueryItem(name: "page", value: "2"),
                               URLQueryItem(name: "q", value: "A & B"), URLQueryItem(name: "genre", value: "Drama"),
                               URLQueryItem(name: "genre", value: "Slice of Life")])
    }

    func testFilterOnlySearchPagesKeepSeasonAndYearIndependent() throws {
        var search = SearchCriteria()
        search.filters = SearchFilters(season: .fall)
        let first = try XCTUnwrap(search.request()).queryItems
        XCTAssertTrue(first.contains(URLQueryItem(name: "season", value: "FALL")))
        XCTAssertFalse(first.contains { $0.name == "year" })

        search.filters = SearchFilters(format: "TV_SHORT", status: "HIATUS", year: 1999, minScore: 81)
        let next = try XCTUnwrap(search.request(page: 2)).queryItems
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: next.map { ($0.name, $0.value ?? "") }),
                       ["sort": "popularity", "page": "2", "format": "TV_SHORT", "status": "HIATUS",
                        "year": "1999", "minScore": "81"])
    }

    func testDiscoveryUsesInclusiveFloorsAndSeasonYearAcrossNewYear() throws {
        func season(_ month: Int, _ day: Int) throws -> AnimeSeason {
            let parts = DateComponents(year: 2026, month: month, day: day, hour: 12)
            return AnimeSeason(containing: try XCTUnwrap(Calendar(identifier: .gregorian).date(from: parts)))
        }
        XCTAssertEqual(try season(3, 31).name, .winter)
        XCTAssertEqual(try season(4, 1).name, .spring)
        XCTAssertEqual(try season(7, 15).name, .summer)
        let fall = try season(12, 5)
        XCTAssertEqual(fall, AnimeSeason(name: .fall, year: 2026))
        XCTAssertEqual(DiscoverShelfKind.bestOfLastSeason.title(in: fall.next), "Best of Fall 2026")
        XCTAssertEqual(DiscoverShelfKind.bestOfLastSeason.title(in: fall), "Best of Summer 2026")

        func query(_ kind: DiscoverShelfKind) -> [String: String] {
            Dictionary(uniqueKeysWithValues: kind.request(in: fall).queryItems.map { ($0.name, $0.value ?? "") })
        }
        XCTAssertEqual(query(.comingNext), ["page": "1", "sort": "popularity", "season": "WINTER",
                                            "year": "2027", "status": "NOT_YET_RELEASED"])
        XCTAssertEqual(query(.topOfSeason)["minScore"], "71")
        XCTAssertEqual(query(.topRated)["minScore"], "81")
        XCTAssertEqual(query(.airing)["status"], "RELEASING")
        XCTAssertEqual(query(.movies)["format"], "MOVIE")
    }

    func testDiscoverPlacesEachRowOnceAndPreloadsTheLandingRow() throws {
        XCTAssertEqual(DiscoverCategory.allCases.flatMap(\.kinds), DiscoverShelfKind.allCases)
        let landing = try XCTUnwrap(DiscoverCategory.allCases.first?.kinds.first)
        XCTAssertTrue(DiscoverShelfKind.firstWave.contains(landing))
    }
}

final class ArtworkTests: XCTestCase {
    @MainActor
    func testEpisodeGridRecoversBusyImagesAndKeepsSavedReadsPrivate() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArtworkProtocol.self]
        let grant = DeviceGrant(deviceId: "fixture", token: "artwork", expiresAt: .distantFuture)
        let client = SeikaiClient(grant: grant, configuration: config)
        let pipeline = ImagePipeline(client: client)
        ArtworkProtocol.log.withLock { $0 = .init() }
        let urls = try (1...25).map { try XCTUnwrap(client.artwork("/v1/thumbnails/7:\($0)?v=2")) }
        let started = Date()
        let loaded = await withTaskGroup(of: Bool.self) { group in
            for url in urls + [urls[0], urls[0]] {
                group.addTask { await pipeline.image(for: url, maxPixelSize: 900) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        XCTAssertEqual(loaded, 27)
        XCTAssertTrue(urls.allSatisfy { pipeline.cachedImage(for: $0, maxPixelSize: 900) != nil })
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.95)
        let saved = try XCTUnwrap(client.artwork("/v1/thumbnails/8:1/saved"))
        let missing = await pipeline.image(for: saved, maxPixelSize: 900)
        XCTAssertNil(missing)
        // A new size must also observe a long server cooldown, even after a remount.
        let cover = try XCTUnwrap(client.artwork("/v1/covers/8"))
        for size in [600, 900] {
            let unavailable = await pipeline.image(for: cover, maxPixelSize: CGFloat(size))
            XCTAssertNil(unavailable)
        }
        let log = ArtworkProtocol.log.withLock { $0 }
        XCTAssertLessThanOrEqual(log.peak, 3)
        XCTAssertEqual(log.counts[urls[0].path], 2)
        XCTAssertEqual(log.counts[saved.path], 1)
        XCTAssertNil(log.counts["/v1/thumbnails/8:1"])
        XCTAssertEqual(log.counts[cover.path], 1)
        XCTAssertEqual(log.counts.values.reduce(0, +), 28)
    }
}

private final class ArtworkProtocol: URLProtocol, @unchecked Sendable {
    struct Log: Sendable {
        var counts = [String: Int]()
        var active = 0, peak = 0
    }
    static let log = Mutex(Log())
    // Four transparent pixels across, two down.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAYAAAB/qH1jAAAAAXNSR0IArs4c6QAAADhlWElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAABKADAAQAAAABAAAAAgAAAABp5CmYAAAAC0lEQVQIHWNgIAQAACIAAaldERcAAAAASUVORK5CYII=")!

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer artwork")
        let attempt = Self.log.withLock { log in
            log.counts[url.path, default: 0] += 1
            log.active += 1
            log.peak = max(log.peak, log.active)
            return log.counts[url.path]!
        }
        let status: Int
        switch url.path {
        case "/v1/thumbnails/8:1/saved":
            XCTAssertEqual(url.query, "quality=large")
            status = 404
        case "/v1/covers/8":
            XCTAssertNil(url.query)
            status = 429
        default:
            XCTAssertEqual(url.query, "v=2&quality=large")
            status = url.path == "/v1/thumbnails/7:1" && attempt == 1 ? 503 : 200
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(12)) { [self] in
            Self.log.withLock { $0.active -= 1 }
            let fields = status == 503 ? ["X-Artwork-Busy": "1", "Retry-After": "1"]
                : status == 429 ? ["Retry-After": "60"] : [:]
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if status == 200 { client?.urlProtocol(self, didLoad: Self.png) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
