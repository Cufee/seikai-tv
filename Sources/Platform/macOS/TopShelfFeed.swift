import AppKit
import Foundation

/// Optional Continue Watching feed for a local launcher. Selecting an item opens its `seikai://` link.
@MainActor
enum TopShelfFeed {
    struct Feed: Encodable {
        var version = 1
        let updated: String
        let sections: [Section]
    }

    struct Section: Encodable {
        let title: String
        let items: [Item]
    }

    struct Item: Encodable {
        let id: String
        let title: String
        let subtitle: String?
        let image: String?
        let shape: String
        let progress: Double?
        let link: String
    }

    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "org.example.seikai.mac" }
    static let folder: URL? = {
        guard let path = Bundle.main.object(forInfoDictionaryKey: "SeikaiShelfFolder") as? String,
              !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        return URL.applicationSupportDirectory.appending(path: path, directoryHint: .isDirectory)
    }()

    private static var lastWritten: Data?
    /// Advances on sign-out: a publish that started for the old account must not write afterwards.
    private static var account = 0

    /// Writes the feed from what Home shows now, once signed in: with nothing in progress it has no
    /// sections, so the launcher never shows a list that is gone.
    static func publish(from appState: AppState) async {
        guard appState.isConnected, appState.libraryPhase == .loaded else { return }
        let account = account
        let pipeline = ImagePipeline.shared
        guard let art = artFolder else { return }
        try? FileManager.default.createDirectory(at: art, withIntermediateDirectories: true)
        for episode in episodes(appState) {
            guard !Task.isCancelled, account == Self.account else { return }
            guard let anime = episode.baseAnime else { continue }
            let file = art.appendingPathComponent(artName(anime.id, episode.episodeNumber))
            if FileManager.default.fileExists(atPath: file.path) { continue }
            if let url = episode.thumbnailURL.flatMap(URL.init(string:)),
               let picture = await pipeline.image(for: url, maxPixelSize: ArtworkSize.thumbnail(scale: 1)),
               let jpeg = jpegData(picture) {
                guard !Task.isCancelled, account == Self.account else { return }
                try? jpeg.write(to: file, options: .atomic)
            }
        }
        // A newer publish replaced this one, or the account signed out while artwork loaded.
        guard !Task.isCancelled, account == Self.account, appState.isConnected else { return }
        write(from: appState, pruneArt: true)
    }

    /// After a sign-out, remove the previous account's feed and artwork.
    static func clear() {
        guard let artFolder else { return }
        account += 1
        lastWritten = nil
        writeFeed(sections: [])
        removeStaleArt(in: artFolder, keeping: [])
    }

    /// The same feed without fetching artwork, for when the app is about to quit.
    static func publishCached(from appState: AppState) {
        guard appState.isConnected, appState.libraryPhase == .loaded else { return }
        write(from: appState, pruneArt: false)
    }

    private static var artFolder: URL? { folder?.appendingPathComponent(bundleID, isDirectory: true) }
    private static func artName(_ media: Int, _ episode: Int) -> String { "saved-\(media)-\(episode).jpg" }

    private static func episodes(_ appState: AppState) -> ArraySlice<AnimeEpisode> {
        appState.continueWatchingEpisodes.filter { $0.baseAnime != nil }.prefix(12)
    }

    private static func write(from appState: AppState, pruneArt: Bool) {
        guard let artFolder else { return }
        var items: [Item] = []
        for episode in episodes(appState) {
            guard let anime = episode.baseAnime else { continue }
            let file = artFolder.appendingPathComponent(artName(anime.id, episode.episodeNumber))
            let minutes = appState.minutesLeft(mediaId: anime.id, episodeNumber: episode.episodeNumber)
            items.append(Item(
                id: "\(anime.id)-e\(episode.episodeNumber)",
                title: anime.displayTitle,
                subtitle: "Episode \(episode.episodeNumber)" + (minutes.map { " · \($0) min left" } ?? ""),
                image: FileManager.default.fileExists(atPath: file.path) ? file.path : nil,
                shape: "wide",
                progress: appState.watchedFraction(mediaId: anime.id, episodeNumber: episode.episodeNumber),
                link: "seikai://episode?media=\(anime.id)&ep=\(episode.episodeNumber)"
            ))
        }
        if pruneArt {
            removeStaleArt(in: artFolder, keeping: Set(items.compactMap { $0.image.map { URL(fileURLWithPath: $0).lastPathComponent } }))
        }

        writeFeed(sections: items.isEmpty ? [] : [Section(title: "Continue Watching", items: items)])
    }

    private static func writeFeed(sections: [Section]) {
        guard let folder else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Compare without the timestamp, so an unchanged list is not rewritten on every refresh.
        guard let body = try? encoder.encode(sections), body != lastWritten else { return }
        let feed = Feed(updated: ISO8601DateFormatter().string(from: Date()), sections: sections)
        guard let data = try? encoder.encode(feed) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if (try? data.write(to: folder.appendingPathComponent("\(bundleID).json"), options: .atomic)) != nil {
            lastWritten = body
        }
    }

    private static func jpegData(_ image: NSImage) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    private static func removeStaleArt(in folder: URL, keeping names: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in files where name.hasPrefix("saved-") && name.hasSuffix(".jpg") && !names.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
