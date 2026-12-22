import Foundation

/// Both lists and saves arrive newest first in one /v1/home response, without timestamps.
public struct LibrarySnapshot: Sendable {
    public private(set) var continuity: ContinuityWatchHistory = [:]
    public private(set) var continueWatching: [AnimeEpisode] = []
    public private(set) var lists: [LibraryCollectionList] = []
    private var entries: [Int: LibraryCollectionEntry] = [:]
    private(set) var episodeHistory: ContinuityWatchHistory = [:]
    private var completedEpisodes: Set<String> = []
    private var hiddenShows: Set<Int> = []

    public static let empty = LibrarySnapshot()

    private init() {}

    init(home: CatalogHome, artwork: (String?) -> URL?) throws {
        var byStatus: [CatalogListStatus: [LibraryCollectionEntry]] = [:]
        for item in home.library {
            let media = try item.show.media(artwork: artwork)
            let entry = LibraryCollectionEntry(
                mediaId: media.id, media: media,
                listData: AnimeEntryListData(progress: nil, score: nil, status: item.status.viewStatus, repeatCount: nil)
            )
            entries[media.id] = entry
            byStatus[item.status, default: []].append(entry)
        }
        lists = CatalogListStatus.allCases.compactMap { status in
            byStatus[status].map { LibraryCollectionList(type: status.viewStatus, status: status.viewStatus, entries: $0) }
        }

        for save in home.recent {
            let key = save.show.id
            guard let number = Int(save.episodeId.dropFirst(key.count + 1)), number > 0,
                  save.episodeId == "\(key):\(number)" else { continue }
            if save.completed { completedEpisodes.insert(save.episodeId) }
            let media = try save.show.media(artwork: artwork)
            let bookmark = ContinuityWatchHistoryItem(
                mediaId: media.id, episodeNumber: number, filepath: nil,
                currentTime: Double(save.positionMs) / 1000, duration: Double(save.durationMs) / 1000,
                kind: nil, timeUpdated: nil
            )
            episodeHistory[save.episodeId] = bookmark
            // Detail cards keep every save. Only the newest can appear on Home.
            guard continuity[key] == nil else { continue }
            continuity[key] = bookmark
            // Completion is sticky even during a rewatch. /playbacks resumes below 90%.
            if save.positionMs > 0, save.positionMs * 10 < save.durationMs * 9 {
                // History must never trigger a provider lookup, even on a cache miss.
                continueWatching.append(AnimeEpisode(media: media, number: number,
                                                      thumbnail: artwork("/v1/thumbnails/\(save.episodeId)/saved")))
            }
        }
    }

    mutating func setContinueWatchingHidden(_ hidden: Bool, episode: AnimeEpisode, at index: Int) {
        guard let id = episode.baseAnime?.id else { return }
        if hidden {
            hiddenShows.insert(id)
            continueWatching.removeAll { $0.baseAnime?.id == id }
        } else {
            hiddenShows.remove(id)
            guard !continueWatching.contains(where: { $0.baseAnime?.id == id }) else { return }
            continueWatching.insert(episode, at: min(index, continueWatching.count))
        }
    }

    /// Home omits hidden saves, but the show's page still needs their progress. Never copy shelf
    /// membership: a new save can put the show back, including on a different device.
    mutating func retainHiddenHistory(from previous: LibrarySnapshot) {
        hiddenShows = previous.hiddenShows
        for (key, save) in previous.episodeHistory where hiddenShows.contains(save.mediaId) && episodeHistory[key] == nil {
            episodeHistory[key] = save
            if previous.completedEpisodes.contains(key) { completedEpisodes.insert(key) }
        }
        for id in hiddenShows where continuity[String(id)] == nil {
            continuity[String(id)] = previous.continuity[String(id)]
        }
    }

    /// The 36 recent saves are not a series-wide watched count.
    public func isCompleted(mediaId: Int, episodeNumber: Int) -> Bool {
        completedEpisodes.contains("\(mediaId):\(episodeNumber)")
    }

    public func entry(for mediaId: Int) -> LibraryCollectionEntry? { entries[mediaId] }

    public func entries(withStatus status: String) -> [LibraryCollectionEntry] {
        lists.first { $0.status == status }?.entries ?? []
    }

    public var allMedia: [BaseAnime] { lists.flatMap { $0.entries ?? [] }.compactMap(\.media) }

    public var isEmpty: Bool { continueWatching.isEmpty && lists.isEmpty }
}

/// How a list in the Library tab is ordered.
public enum LibrarySort: String, CaseIterable, Identifiable, Sendable {
    case recent, title

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recent: return "Recently Updated"
        case .title: return "Title"
        }
    }

    public func sorted(_ entries: [LibraryCollectionEntry]) -> [LibraryCollectionEntry] {
        switch self {
        case .recent: return entries
        case .title:
            return entries.sorted {
                ($0.media?.displayTitle ?? "").localizedCaseInsensitiveCompare($1.media?.displayTitle ?? "") == .orderedAscending
            }
        }
    }
}
