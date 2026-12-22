import Foundation

/// Both lists and saves arrive newest first in one /v1/home response, without timestamps.
public struct LibrarySnapshot: Sendable {
    public private(set) var continuity: ContinuityWatchHistory = [:]
    public private(set) var continueWatching: [AnimeEpisode] = []
    public private(set) var lists: [LibraryCollectionList] = []
    private var entries: [Int: LibraryCollectionEntry] = [:]
    private(set) var episodeHistory: ContinuityWatchHistory = [:]
    private var completedEpisodes: Set<String> = []
    private var retainedShows: Set<Int> = []
    private(set) var viewerTargets: [Int: (number: Int, count: Int, homeRead: Int)] = [:]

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
            retainedShows.insert(id)
            continueWatching.removeAll { $0.baseAnime?.id == id }
        } else {
            guard !continueWatching.contains(where: { $0.baseAnime?.id == id }) else { return }
            continueWatching.insert(episode, at: min(index, continueWatching.count))
        }
    }

    /// The private show response includes hidden saves and episodes outside Home's 36-save window.
    /// Use the server's recommendation, not the highest episode number (which misses rewatches).
    mutating func applyViewer(_ viewer: CatalogViewer, for id: Int, episodes: [AnimeEpisode], homeRead: Int) {
        guard viewer.showId == String(id), !episodes.isEmpty else { return }
        viewerTargets[id] = nil
        for episode in episodes {
            let number = episode.episodeNumber
            let key = "\(id):\(number)"
            if let save = viewer.progress[key] {
                retainedShows.insert(id)
                episodeHistory[key] = ContinuityWatchHistoryItem(
                    mediaId: id, episodeNumber: number, filepath: nil,
                    currentTime: Double(save.positionMs) / 1000, duration: Double(save.durationMs) / 1000,
                    kind: nil, timeUpdated: nil)
                if save.completed { completedEpisodes.insert(key) }
            }
            if key == viewer.episodeId, viewer.episodeCount == episodes.count, !viewer.progress.isEmpty {
                viewerTargets[id] = (number, episodes.count, homeRead)
                continuity[viewer.showId] = viewer.action == "resume" ? episodeHistory[key] : nil
            }
        }
    }

    /// Only a newer Home read with visible progress supersedes the private recommendation. Never
    /// copy shelf membership: a new save can put the show back, including on a different device.
    mutating func retainHistory(from previous: LibrarySnapshot, read: Int) {
        retainedShows = previous.retainedShows
        for id in retainedShows {
            let target = previous.viewerTargets[id]
            if continuity[String(id)] == nil || (target?.homeRead ?? -1) >= read {
                viewerTargets[id] = target
                continuity[String(id)] = previous.continuity[String(id)]
            }
        }
        for (key, save) in previous.episodeHistory where retainedShows.contains(save.mediaId) {
            guard episodeHistory[key] == nil || viewerTargets[save.mediaId] != nil else { continue }
            episodeHistory[key] = save
            if previous.completedEpisodes.contains(key) { completedEpisodes.insert(key) }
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
