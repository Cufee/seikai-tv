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
