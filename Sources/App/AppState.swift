import Foundation
import SwiftUI

public enum LoadPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

@MainActor
@Observable
public final class AppState {
    // MARK: Connection

    public private(set) var isConnected = false
    public private(set) var didFinishLaunchConnect = false
    private var grantCheck: Task<Void, Never>?
    private var account: PairedAccount?
    var accountName: String? { account?.name }
    var storageError: String?
    var serverHost: String { client.host }
    public private(set) var signOutCount = 0
    private var historyReadID = 0
    private var appliedHistoryID = 0
    private var viewerReads: [Int: UUID] = [:]
    public private(set) var library = LibrarySnapshot.empty
    public var continuityHistory: ContinuityWatchHistory { library.continuity }
    public var libraryPhase: LoadPhase = .idle
    public var refreshError: String?
    var detailError: String?
    private(set) var episodeTitles = EpisodeTitles()
    private var titleLookup: (show: Int, task: Task<Void, Never>)?
    public let discovery = DiscoveryCatalog()
    public let search = SearchCatalog()
    public var continueWatchingEpisodes: [AnimeEpisode] { library.continueWatching }

    public nonisolated static let statusOrder = CatalogListStatus.allCases.map(\.viewStatus)

    public static func statusTitle(_ status: String?) -> String {
        switch status?.uppercased() {
        case "PLANNING": "Planning"
        case "PAUSED": "Paused"
        case "COMPLETED": "Completed"
        case "DROPPED": "Dropped"
        default: "Watching"
        }
    }

    public func listEntry(for mediaId: Int) -> LibraryCollectionEntry? { library.entry(for: mediaId) }

    // MARK: Player session (in-place episode switching)

    public var activeItem: PlaybackItem?
    public var activeEpisodeQueue: [AnimeEpisode] = []
    public var activeAnime: BaseAnime?
    /// The episode being started, shown on the loading screen before a stream URL exists.
    public var pendingEpisode: AnimeEpisode?
    public var isStartingStream = false
    /// What the server last reported about the stream being started or played.
    public var streamActivity = StreamActivity.loadingEpisodes
    public var autoNext = AutoNextController()
    public var continuity = ContinuityController()
    public var sourceRecovery = StallRecoveryController()
    public var metrics = PlaybackMetrics()
    public var playerPresentationError: String?
    private var skipRequest: SkipRequest? {
        SkipRequest(playback: activeItem?.id, duration: engine.displayDuration, confirmed: engine.positionConfirmed)
    }
    private var loadedSkips: (request: SkipRequest, marks: PlaybackSkips)?
    private var playbackSkips: PlaybackSkips? {
        // The duration can change before the next monitor tick cancels the old request.
        guard let loadedSkips, loadedSkips.request == skipRequest else { return nil }
        return loadedSkips.marks
    }
    var skipSegments: [PlayerSkipSegment] {
        guard let marks = playbackSkips else { return [] }
        // TV Kit checks the current interval on every playhead update. Only
        // look for a successor when it could take over a matching ending.
        let atEnding = marks.finalCredits.map { engine.currentTime >= $0.start } ?? false
        return marks.playerSegments(mode: skipMode, autoplay: autoPlayNextEnabled,
                                    hasNext: atEnding && nextEpisodeInQueue != nil)
    }
    var finalCreditsStart: Double? { playbackSkips?.finalCredits?.start }

    // Source selection & stall recovery state
    public var availableSources: [Release] = []
    public var isLoadingSources = false
    public var sourcesError: String?
    private(set) var activeSource: Release?
    /// Transient chip message when automatic recovery switches or retries a source.
    public var recoveryNotice: String?
    /// Updated by `PlayerUIModel` so scrubbing never counts toward stall recovery.
    public var isUserScrubbing = false
    /// Updated by `PlayerUIModel` so automatic recovery pauses while the viewer browses sources.
    public var isSourcePickerOpen = false

    public var canChangeSource: Bool { activeAnime != nil && pendingEpisode != nil && !isStartingStream }

    public var isPlayerPresented: Bool {
        activeItem != nil || isStartingStream || playerPresentationError != nil
    }

    // MARK: Preferences (non-secret; `UserDefaults`)

    public var autoPlayNextEnabled: Bool { didSet { defaults.set(autoPlayNextEnabled, forKey: "pref.autoPlayNext") } }
    var skipMode: SkipMode { didSet { defaults.set(skipMode.rawValue, forKey: "pref.skipMode") } }
    public var levelsVolume: Bool {
        didSet {
            defaults.set(levelsVolume, forKey: "pref.levelVolume")
            loudness.setOn(levelsVolume, on: engine)
        }
    }
    public var playbackRate: Float { didSet { defaults.set(playbackRate, forKey: "pref.playbackRate") } }
    public var stillWatchingLimit: Int { didSet { defaults.set(stillWatchingLimit, forKey: "pref.stillWatchingLimit") } }
    public var showPlaybackStatsOverlay: Bool { didSet { defaults.set(showPlaybackStatsOverlay, forKey: "pref.statsOverlay") } }
    public var channelChangesEpisode: Bool { didSet { defaults.set(channelChangesEpisode, forKey: "pref.channelChangesEpisode") } }
    public var colorKeysEnabled: Bool { didSet { defaults.set(colorKeysEnabled, forKey: "pref.colorKeys") } }
    public var playPauseStartsPlayback: Bool { didSet { defaults.set(playPauseStartsPlayback, forKey: "pref.playPauseStarts") } }

    private static let resolutionKey = "pref.videoResolution"
    private(set) var preferredResolution: String? {
        didSet { defaults.set(preferredResolution, forKey: Self.resolutionKey) }
    }
    private let defaults: UserDefaults

    // MARK: Subsystems

    /// The only place a concrete engine is named. Uses production libmpv (MPVKit) by default.
    public let engine: any PlaybackEngine
    public let buildProfile = BuildProfileInfo.loadCurrent()
    private(set) var client: SeikaiClient

    private var monitorTask: Task<Void, Never>?
    private var skipTask: Task<Void, Never>?
    private let loudness: LoudnessMatcher
    /// True while a panel is open over the player: the Up Next countdown waits, so the next episode
    /// doesn't start while the viewer is choosing one in the Episodes row.
    public var isAutoNextHeld = false
    private var playGeneration = 0
    private let transitionAudio = HeadphonePlayback()
    private var audioInterruptions = 0
    private var pauseOnLoad = false
    private var playStarted: TimeInterval?
    private var preparingMs = 0
    private var lastAdvanceStartedAt: Date?
    private var startsFromBeginning = false
    private var pendingResume: Double?
    private var releaseAttempts = ReleaseAttempts()
    private var sourceLookup: Task<[Release], Error>?
    private var preparation: Task<Playback, Error>?
    private var writer: PlaybackWriter?
    private var closing: Task<Void, Never>?
    private(set) var historyRefresh: Task<Void, Never>?

    private var hasActivated = false
    private var backgrounded = false
    private var detailTabs: Set<AppTab> = []
    public var selectedTab: AppTab = .home {
        didSet { if selectedTab != oldValue { updateCatalogVisibility() } }
    }
    /// A show to open on Home once the library loads after a `seikai://` link.
    public var debugDetailMediaId: Int?

    /// Opens `seikai://episode?media=<AniList id>&ep=<n>` (or `seikai://show?media=<id>`): the show's page
    /// on Home, which starts on Resume for the episode in progress. Returns false for any other link.
    @discardableResult
    public func open(url: URL) -> Bool {
        guard url.scheme == "seikai", url.host == "episode" || url.host == "show",
              let media = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "media" })?.value.flatMap(Int.init) else { return false }
        // Also a player showing only an error: the link's page must not open under it.
        if isPlayerPresented { closePlayer() }
        selectedTab = .home
        debugDetailMediaId = media
        return true
    }

    /// The show a pending `debugDetailMediaId` names: from what is loaded, else from the server, since a
    /// link can name a show Home doesn't list. Nil until connected or when the server doesn't know it.
    public func showForPendingLink() async -> BaseAnime? {
        guard let id = debugDetailMediaId, isConnected else { return nil }
        if let anime = localTitles.first(where: { $0.id == id }) { return anime }
        return await loadAnimeEntry(mediaId: id).0?.media
    }

    private var localTitles: [BaseAnime] {
        continueWatchingEpisodes.compactMap(\.baseAnime) + library.allMedia + discovery.shelves.flatMap(\.items)
    }

    public enum AppTab: String, Hashable {
        case home, library, discover, schedule, settings, search
    }

    public convenience init() { self.init(client: SeikaiClient()) }

    init(client: SeikaiClient, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let levelsVolume = defaults.object(forKey: "pref.levelVolume") as? Bool ?? true
        self.levelsVolume = levelsVolume
        loudness = LoudnessMatcher(defaults: defaults, isOn: levelsVolume)
        preferredResolution = defaults.string(forKey: Self.resolutionKey)
        self.client = client
        autoPlayNextEnabled = defaults.object(forKey: "pref.autoPlayNext") as? Bool ?? true
        skipMode = SkipMode(defaults: defaults)
        playbackRate = defaults.object(forKey: "pref.playbackRate") as? Float ?? 1.0
        stillWatchingLimit = defaults.object(forKey: "pref.stillWatchingLimit") as? Int ?? 3
        showPlaybackStatsOverlay = defaults.object(forKey: "pref.statsOverlay") as? Bool ?? false
        channelChangesEpisode = defaults.object(forKey: "pref.channelChangesEpisode") as? Bool ?? true
        colorKeysEnabled = defaults.object(forKey: "pref.colorKeys") as? Bool ?? true
        playPauseStartsPlayback = defaults.object(forKey: "pref.playPauseStarts") as? Bool ?? true

        let engine = MPVPlaybackEngine()
        self.engine = engine
        engine.setRate(playbackRate)
        // Titles already on hand, for search while a word is still being typed (AniList needs whole words).
        search.localTitles = { [weak self] in self?.localTitles ?? [] }
        engine.onPositionChange = { [weak self] in self?.savePosition() }
        engine.onUnauthorized = { [weak self] in self?.signOut() }
        // Keep the observer across source changes so queued losses survive engine teardown.
        transitionAudio.startPauseOnly { [weak self] in self?.audioInterrupted() }
    }

    public func handleLaunchArgumentsIfNeeded() async {
        guard !didFinishLaunchConnect, NSClassFromString("XCTestCase") == nil else { return }
        defer { didFinishLaunchConnect = true }
        await restoreAccount()
    }

    func restoreAccount() async {
        do {
            let account = try KeychainStore.load()
            storageError = nil
            guard let account, account.grant.expiresAt > .now else {
                signOut()
                return
            }
            await connect(account)
        } catch {
            storageError = error.localizedDescription
        }
    }

    func pair(_ account: PairedAccount) async throws {
        try KeychainStore.save(account)
        await connect(account)
    }

    private func connect(_ account: PairedAccount) async {
        self.account = account
        client = SeikaiClient(grant: account.grant) { [weak self] deviceID in
            guard self?.account?.grant.deviceId == deviceID else { return }
            self?.signOut()
        }
        ImagePipeline.shared = ImagePipeline(client: client)
        isConnected = true
        watchGrant()
        await refreshAll()
        guard isConnected else { return }
        updateCatalogVisibility()
        engine.warmup()
    }

    public func signOut() {
        signOutCount += 1
        grantCheck?.cancel()
        isConnected = false
        do { try KeychainStore.delete() }
        catch { storageError = error.localizedDescription }
        closePlayer()
        loudness.forget()
        historyRefresh = nil
        viewerReads = [:]
        continueWatchingEdit?.cancel()
        continueWatchingEdit = nil
        continueWatchingNotice = nil
        for edit in listEdits.values { edit.task.cancel() }
        listEdits = [:]
        account = nil
        client = SeikaiClient()
        ImagePipeline.shared = ImagePipeline()
        library = .empty
        libraryPhase = .idle
        refreshError = nil
        detailError = nil
        clearEpisodeTitles()
        detailTabs = []
        selectedTab = .home
        debugDetailMediaId = nil
        discovery.reset()
        search.reset()
    }

    // A paused video can be entirely buffered. Check access even when no more ranges are needed.
    private func watchGrant() {
        grantCheck?.cancel()
        grantCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.isConnected else { return }
                await self.refreshAll()
            }
        }
    }

    func finishForTermination() async {
        playGeneration += 1
        grantCheck?.cancel()
        finishPlayback()
        guard let closing else { return }
        await closing.value
        await refreshAll()
    }

    public func handleScenePhase(_ phase: ScenePhase) {
        if phase == .background {
            playStarted = nil
            backgrounded = true
            grantCheck?.cancel()
            discovery.pause()
            search.pause()
            savePosition()
            engine.setBackgrounded(true)
            NowPlayingCoordinator.shared.setBackgrounded(true)
            if let writer {
                Task { [client] in
                    await writer.flush()
                    guard client === self.client else { return }
                    await self.refreshAll()
                }
            }
        } else if phase == .active {
            // connect() owns the launch read. Recheck access on every return, even from inactive.
            let returning = hasActivated || backgrounded
            hasActivated = true
            backgrounded = false
            engine.setBackgrounded(false)
            NowPlayingCoordinator.shared.setBackgrounded(false)
            guard returning, isConnected else { return }
            watchGrant()
            updateCatalogVisibility()
            Task { await refreshAll() }
        }
    }

    func showDetails(_ visible: Bool, in tab: AppTab) {
        if visible { detailTabs.insert(tab) } else { detailTabs.remove(tab) }
        if tab == selectedTab { updateCatalogVisibility() }
    }

    var catalogVisible: Bool {
        isConnected && !backgrounded && !isPlayerPresented && !detailTabs.contains(selectedTab)
    }

    private func updateCatalogVisibility() {
        guard catalogVisible else {
            search.pause()
            discovery.pause()
            return
        }
        clearEpisodeTitles()
        if selectedTab == .search { search.resume(using: client) } else { search.pause() }
        switch selectedTab {
        case .home, .search: discovery.load(using: client, homeOnly: true)
        case .discover: discovery.load(using: client)
        default: discovery.pause()
        }
    }

    public func refreshAll() async {
        guard isConnected else { return }
        guard let account, account.grant.expiresAt > .now else { signOut(); return }
        if let edit = continueWatchingEdit {
            // The edit owns the next Home read, including after a failed write.
            await edit.value
            return
        }
        let client = client
        historyReadID += 1
        let read = historyReadID
        if libraryPhase != .loaded { libraryPhase = .loading }
        do {
            var snapshot = try await client.home()
            // A later read still in flight must not hide the post-playback bookmark.
            guard client === self.client, read > appliedHistoryID else { return }
            appliedHistoryID = read
            if let id = continueWatchingNotice?.removed?.episode.baseAnime?.id, snapshot.continuity[String(id)] != nil {
                continueWatchingNotice = nil // Playback or another device already restored the show.
            }
            snapshot.retainHistory(from: library, read: read)
            library = snapshot
            libraryPhase = .loaded
            refreshError = nil
        } catch {
            guard client === self.client, read == historyReadID else { return }
            let message = SeikaiClientError.viewerMessage(for: error, host: client.host)
            if libraryPhase == .loaded { refreshError = message }
            else { libraryPhase = .failed(message) }
        }
    }

    /// Loads Discover's rows unless fresh ones are already here. `force` retries after a failure.
    public func loadDiscovery(force: Bool = false) {
        guard isConnected else { return }
        discovery.load(using: client, force: force)
    }

    /// Asks again for the rows of one Discover category that are not on screen.
    public func reloadDiscovery(_ category: DiscoverCategory) {
        guard isConnected else { return }
        discovery.reload(category, using: client)
    }

    public func loadSeasonArchive(_ season: AnimeSeason) async {
        guard isConnected else { return }
        await discovery.loadArchive(season, using: client)
    }

    public func setSearchQuery(_ query: String) {
        search.setQuery(query, using: client)
    }

    public func toggleSearchGenre(_ genre: String) {
        search.toggleGenre(genre, using: client)
    }

    public func setSearchSort(_ sort: SearchSort) {
        search.setSort(sort, using: client)
    }

    public func loadMoreSearchResults() {
        search.loadMore(using: client)
    }

    public func retrySearch() {
        search.retry(using: client)
    }

    public func clearSearchFilters(includeQuery: Bool = true) {
        search.clearFilters(includeQuery: includeQuery, using: client)
    }

    struct ContinueWatchingNotice: Identifiable {
        let id = UUID()
        let message: String
        let removed: (episode: AnimeEpisode, index: Int)?
    }

    private(set) var continueWatchingNotice: ContinueWatchingNotice?
    private(set) var continueWatchingEdit: Task<Void, Never>?

    func removeFromContinueWatching(_ episode: AnimeEpisode) {
        guard let index = continueWatchingEpisodes.firstIndex(where: { $0.id == episode.id }) else { return }
        editContinueWatching(episode, at: index, hidden: true)
    }

    func dismissContinueWatchingNotice(_ notice: ContinueWatchingNotice, undo: Bool = false) {
        guard continueWatchingNotice?.id == notice.id else { return }
        continueWatchingNotice = nil
        if undo, let removed = notice.removed {
            editContinueWatching(removed.episode, at: removed.index, hidden: false)
        }
    }

    private func editContinueWatching(_ episode: AnimeEpisode, at index: Int, hidden: Bool) {
        guard isConnected, continueWatchingEdit == nil, let show = episode.baseAnime else { return }
        // Don't apply a racing Home response (or error) even if it arrives before the write reply.
        historyReadID += 1
        appliedHistoryID = historyReadID
        continueWatchingNotice = nil
        continueWatchingEdit = Task { [client, closing] in
            // A final progress save would otherwise immediately unhide the show.
            await closing?.value
            guard client === self.client, !Task.isCancelled else { return }
            do {
                try await client.setContinueWatchingHidden(hidden, mediaId: show.id)
                guard client === self.client else { return }
                library.setContinueWatchingHidden(hidden, episode: episode, at: index)
                if hidden {
                    continueWatchingNotice = ContinueWatchingNotice(
                        message: "Removed \(show.displayTitle) from Continue Watching", removed: (episode, index))
                }
            } catch {
                guard client === self.client else { return }
                continueWatchingNotice = ContinueWatchingNotice(
                    message: SeikaiClientError.viewerMessage(for: error, host: client.host),
                    removed: hidden ? nil : (episode, index))
            }
            continueWatchingEdit = nil
            await refreshAll()
        }
    }

    private var listEdits: [Int: (id: UUID, status: String?, task: Task<Void, Never>)] = [:]

    func listStatus(for mediaId: Int) -> String? {
        if let edit = listEdits[mediaId] { return edit.status }
        return listEntry(for: mediaId)?.listData?.status
    }

    /// A cold add may need to fetch details and retry before a subsequent remove can run.
    func setListStatus(mediaId: Int, status: String?) {
        guard isConnected else { return }
        let id = UUID()
        let previous = listEdits[mediaId]?.task
        let task = Task { [client] in
            await previous?.value
            guard self.client === client, !Task.isCancelled else { return }
            defer { if listEdits[mediaId]?.id == id { listEdits[mediaId] = nil } }
            do {
                try await client.setListStatus(mediaId: mediaId, status: status)
                guard self.client === client else { return }
                await refreshAll()
            } catch {
                guard self.client === client else { return }
                refreshError = SeikaiClientError.viewerMessage(for: error, host: client.host)
            }
        }
        listEdits[mediaId] = (id, status, task)
    }

    public func loadAnimeEntry(mediaId: Int, replacing preview: [AnimeEpisode]? = nil) async -> (AnimeEntry?, [AnimeEpisode]) {
        let client = client
        let read = UUID(), homeRead = historyReadID, generation = playGeneration
        viewerReads[mediaId] = read
        defer { if viewerReads[mediaId] == read { viewerReads[mediaId] = nil } }
        detailError = nil
        do {
            async let viewer = preview == nil ? client.viewer(mediaId) : nil
            let detail = try await client.show(mediaId, waitForDetails: preview != nil)
            guard client === self.client, !Task.isCancelled else { return (nil, []) }
            if let preview {
                guard detail.0.freshness?.stale == false else { return (nil, []) }
                if preview.map(\.episodeNumber) == detail.1.map(\.episodeNumber) { return detail }
            }
            // The catalog remains playable on older servers or if private history is unavailable.
            do {
                var state = try await viewer
                if state?.matches(detail.1) != true, client === self.client, !Task.isCancelled {
                    state = try await client.viewer(mediaId)
                }
                if let state, client === self.client, !Task.isCancelled, viewerReads[mediaId] == read,
                   generation == playGeneration, homeRead >= appliedHistoryID || library.continuity[String(mediaId)] == nil {
                    library.applyViewer(state, for: mediaId, episodes: detail.1, homeRead: homeRead)
                }
            } catch { /* Keep the last known bookmark. */ }
            guard client === self.client, !Task.isCancelled else { return (nil, []) }
            return detail
        } catch {
            if preview == nil, client === self.client, !Task.isCancelled, viewerReads[mediaId] == read {
                detailError = SeikaiClientError.viewerMessage(for: error, host: client.host)
            }
            return (nil, [])
        }
    }

    private func clearEpisodeTitles() {
        guard let titleLookup else { return }
        titleLookup.task.cancel()
        self.titleLookup = nil
        episodeTitles = EpisodeTitles()
    }

    /// Details and the player share one optional lookup without delaying playback.
    func loadEpisodeTitles(for show: Int) {
        guard isConnected, titleLookup?.show != show else { return }
        clearEpisodeTitles()
        titleLookup = (show, Task { [weak self, client] in
            var titles = EpisodeTitles()
            for attempt in 0..<3 {
                let response = await client.episodeTitles(show)
                guard !Task.isCancelled, self?.client === client else { return }
                // A partial guide may already contain useful names for this show.
                titles.merge(response)
                self?.episodeTitles = titles
                guard attempt < 2, let delay = response.retryAfter, (1...60).contains(delay) else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        })
    }

    /// The episode Play starts: the one in progress, else the next one. Never one that hasn't aired.
    public func nextUpEpisode(mediaId: Int, entry: AnimeEntry?, episodes all: [AnimeEpisode], anime: BaseAnime? = nil) -> AnimeEpisode? {
        let show = entry?.media ?? anime
        guard !all.isEmpty else { return entry?.nextEpisode.flatMap { Self.hasAired($0, of: show) ? $0 : nil } }
        let episodes = all.lazy.filter { Self.hasAired($0, of: show) }
        if let target = library.viewerTargets[mediaId], target.count == all.count,
           let ep = episodes.first(where: { $0.episodeNumber == target.number }) {
            return ep
        }
        if let saved = continuityHistory["\(mediaId)"] {
            let finished = saved.duration > 0 && saved.currentTime / saved.duration >= continuity.resumeMaxFraction
            if !finished, let ep = episodes.first(where: { $0.episodeNumber == saved.episodeNumber }) {
                return ep
            }
            if finished, let ep = episodes.first(where: { $0.episodeNumber > saved.episodeNumber }) {
                return ep
            }
        }
        if let next = entry?.nextEpisode,
           let ep = episodes.first(where: { $0.episodeNumber == next.episodeNumber }) {
            return ep
        }
        let watched = entry?.listData?.progress ?? listEntry(for: mediaId)?.listData?.progress ?? 0
        return episodes.first(where: { $0.episodeNumber > watched }) ?? episodes.first
    }

    /// Seconds to resume from for an episode, or 0 to start from the beginning.
    public func resumePosition(mediaId: Int, episodeNumber: Int) -> Double {
        continuity.recommendedResumeTime(from: library.episodeHistory["\(mediaId):\(episodeNumber)"])
    }

    /// Watched fraction (0…1) of the saved position for an episode.
    public func watchedFraction(mediaId: Int, episodeNumber: Int) -> Double? {
        guard let saved = library.episodeHistory["\(mediaId):\(episodeNumber)"],
              saved.duration > 0, saved.currentTime > 5 else { return nil }
        return min(1, max(0, saved.currentTime / saved.duration))
    }

    /// Minutes left in an episode that would resume (nil when playback would start from the beginning).
    public func minutesLeft(mediaId: Int, episodeNumber: Int) -> Int? {
        guard let saved = library.episodeHistory["\(mediaId):\(episodeNumber)"],
              saved.duration > 60, continuity.recommendedResumeTime(from: saved) > 0 else { return nil }
        return max(1, Int(((saved.duration - saved.currentTime) / 60).rounded()))
    }

    public var previousEpisodeInQueue: AnimeEpisode? {
        guard let current = activeItem else { return nil }
        return activeEpisodeQueue.lazy
            .filter { $0.episodeNumber < current.episodeNumber }
            .max { $0.episodeNumber < $1.episodeNumber }
    }

    /// The episode after this one, if it has aired: Up Next, auto-play and Channel + never offer one
    /// that hasn't come out yet.
    public var nextEpisodeInQueue: AnimeEpisode? {
        guard let current = activeItem else { return nil }
        let show = activeAnime
        return activeEpisodeQueue.lazy
            .filter { $0.episodeNumber > current.episodeNumber && Self.hasAired($0, of: show) }
            .min { $0.episodeNumber < $1.episodeNumber }
    }

    /// Whether an episode of the playing show is out. A downloaded file proves it, whatever the schedule
    /// says; otherwise the show's next airing episode bounds it, and counts as out once its time passes
    /// (data loaded before it aired would otherwise hide it).
    public func hasAired(_ episode: AnimeEpisode) -> Bool { Self.hasAired(episode, of: activeAnime) }

    /// The same for any show's episode, such as on its detail page.
    public static func hasAired(_ episode: AnimeEpisode, of anime: BaseAnime?) -> Bool {
        if episode.localFile != nil { return true }
        var aired = anime?.airedEpisodeCount ?? .max
        var scheduledHasAired = false
        if let next = anime?.nextAiringEpisode, let number = next.episode,
           let airingAt = next.airingAt, Date(timeIntervalSince1970: TimeInterval(airingAt)) <= .now {
            aired = max(aired, number)
            scheduledHasAired = true
        }
        // A show that hasn't started lists placeholders for its planned episodes; none is out until
        // its scheduled airing passes.
        if anime?.status == "NOT_YET_RELEASED", !scheduledHasAired { return false }
        return episode.episodeNumber <= aired
    }

    /// When an episode that hasn't aired is due: "Airs Tue 3:30 PM" for the scheduled one, else nil.
    public func airingLabel(_ episode: AnimeEpisode) -> String? { Self.airingLabel(episode, of: activeAnime) }

    public static func airingLabel(_ episode: AnimeEpisode, of anime: BaseAnime?) -> String? {
        guard let next = anime?.nextAiringEpisode, next.episode == episode.episodeNumber,
              let airingAt = next.airingAt else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(airingAt))
        return "Airs " + date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    public func jumpToEpisodeNumber(_ number: Int) async {
        guard let anime = activeAnime,
              let ep = activeEpisodeQueue.first(where: { $0.episodeNumber == number }), hasAired(ep),
              let current = activeItem, !isStartingStream else { return }
        guard number != current.episodeNumber else { return }
        await play(anime: anime, episode: ep, queue: activeEpisodeQueue)
    }

    /// What Channel − does now: the previous episode in the first 10 s, else restart this one (nil).
    /// The confirmation's label and the action both read this, so they can't disagree.
    public var previousEpisodeTarget: AnimeEpisode? {
        engine.currentTime > 10 ? nil : previousEpisodeInQueue
    }

    public func previousEpisodeOrRestart() async {
        guard let prev = previousEpisodeTarget else {
            engine.seek(to: 0)
            return
        }
        await jumpToEpisodeNumber(prev.episodeNumber)
    }

    public func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        engine.setRate(rate)
    }

    // MARK: - Playback & In-Place Next Episode

    /// A cover must close before the player can appear. A disconnect, account change or
    /// another Play while the cover animates cancels the deferred request.
    func playAfterDismissal(anime: BaseAnime, episode: AnimeEpisode? = nil, queue: [AnimeEpisode]?,
                            selection: (source: Release, choices: [Release])? = nil) -> @MainActor () async -> Void {
        return { [weak self, client, playGeneration, audioInterruptions] in
            guard let self, self.audioInterruptions == audioInterruptions,
                  self.client === client, self.playGeneration == playGeneration else { return }
            await self.play(anime: anime, episode: episode, queue: queue, selection: selection)
        }
    }

    private func audioInterrupted() {
        audioInterruptions += 1
        if isStartingStream || activeItem == nil {
            pauseOnLoad = true
            return
        }
        // A loss queued before load installed its observer can arrive during startup.
        // Never re-pause an engine that already owns a same-headphone return.
        let advancing = autoNext.state == .advancing
        if !engine.pauseRequested, engine.ttffMs == nil || engine.endReason != .none || engine.lastError != nil || advancing {
            engine.pause()
        }
        if engine.eofReached || advancing { autoNext.dismiss() }
    }

    private func beginPlayback(paused: Bool = false) {
        playGeneration += 1
        isStartingStream = true
        pauseOnLoad = paused
        finishPlayback()
    }

    public func play(anime: BaseAnime, episode: AnimeEpisode? = nil, queue: [AnimeEpisode]? = nil,
                     fromBeginning: Bool = false, selection: (source: Release, choices: [Release])? = nil) async {
        guard isConnected, !isStartingStream else { return }
        playStarted = ProcessInfo.processInfo.systemUptime
        beginPlayback()
        let generation = playGeneration
        startsFromBeginning = fromBeginning
        pendingResume = fromBeginning ? 0 : nil
        releaseAttempts = ReleaseAttempts()
        activeAnime = anime
        pendingEpisode = episode
        activeEpisodeQueue = queue ?? []
        activeSource = nil
        availableSources = []
        isLoadingSources = false
        sourcesError = nil
        recoveryNotice = nil
        playerPresentationError = nil
        streamActivity = .loadingEpisodes
        sourceRecovery = StallRecoveryController()
        updateCatalogVisibility()
        await closing?.value
        guard generation == playGeneration else { return }
        if activeEpisodeQueue.isEmpty {
            let (entry, episodes) = await loadAnimeEntry(mediaId: anime.id)
            guard generation == playGeneration else { return }
            activeEpisodeQueue = episodes
            activeAnime = entry?.media ?? anime
        }
        let target = episode?.episodeNumber ?? nextUpEpisode(mediaId: anime.id, entry: nil,
            episodes: activeEpisodeQueue, anime: activeAnime)?.episodeNumber
        guard let selected = activeEpisodeQueue.first(where: { $0.episodeNumber == target }), hasAired(selected) else {
            playerPresentationError = detailError ?? "This episode isn’t available yet."
            reportPlay()
            isStartingStream = false
            return
        }
        pendingEpisode = selected
        loadEpisodeTitles(for: anime.id)
        if let selection {
            availableSources = selection.choices
            recordSelection(selection.source)
            await open(selection.source, position: pendingResume)
        } else {
            await findAndOpen(position: pendingResume)
        }
    }

    private func findAndOpen(position: Double?) async {
        let generation = playGeneration
        streamActivity = .findingRelease
        await loadSourcesForCurrentEpisode(forPlayback: true)
        guard generation == playGeneration else { return }
        guard let source = releaseAttempts.firstAfterLookup(in: availableSources, preferredResolution: preferredResolution) else {
            playerPresentationError = sourcesError ?? "No releases found for this episode."
            reportPlay()
            isStartingStream = false
            return
        }
        await open(source, position: position)
    }

    public func loadSourcesForCurrentEpisode(forPlayback: Bool = false) async {
        guard !isLoadingSources, let anime = activeAnime, let episode = pendingEpisode else { return }
        let generation = playGeneration
        isLoadingSources = true
        sourcesError = nil
        do {
            let lookup = Task { [client] in
                try await client.releases("\(anime.id):\(episode.episodeNumber)", forPlayback: forPlayback)
            }
            sourceLookup = lookup
            let items = try await lookup.value
            guard generation == playGeneration else { return }
            availableSources = items
            if let current = items.first(where: isCurrentSource) { activeSource = current }
        } catch {
            guard generation == playGeneration else { return }
            sourcesError = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
        sourceLookup = nil
        isLoadingSources = false
    }

    func isCurrentSource(_ source: Release) -> Bool { source.id == activeSource?.id }

    var releaseQualities: ReleaseQualities {
        ReleaseQualities(sources: availableSources, current: activeSource, height: engine.videoHeight)
    }

    // Auto restores the server default for future starts and lets the current
    // stream keep playing. Pinning its current quality also needs no reload.
    func selectQuality(_ resolution: String?) -> Release? {
        guard canChangeSource else { return nil }
        guard let resolution else {
            preferredResolution = nil
            if sourceRecovery.isManuallySelectedSource { sourceRecovery = StallRecoveryController() }
            return nil
        }
        guard let source = releaseQualities.byResolution[resolution] else { return nil }
        preferredResolution = resolution
        return isCurrentSource(source) ? nil : source
    }

    func switchToSource(_ source: Release, manual: Bool) async {
        guard canChangeSource, let source = availableSources.first(where: { $0.id == source.id })
            ?? (isCurrentSource(source) ? activeSource : nil) else { return }
        let position = activeItem == nil ? pendingResume : (engine.confirmedTime ?? pendingResume)
        // Changing quality isn't a Play command. Keep pause intent, not permission to resume.
        beginPlayback(paused: activeItem == nil ? pauseOnLoad : engine.pauseRequested)
        isLoadingSources = false
        playerPresentationError = nil
        if manual { recordSelection(source) }
        await open(source, position: position)
    }

    private func recordSelection(_ source: Release) {
        if let resolution = source.videoResolution { preferredResolution = resolution }
        playStarted = nil
        sourceRecovery.recordManualSelection()
    }

    private func open(_ source: Release, position: Double?,
                      attempt: Int = 1, began: Date = Date()) async {
        guard let anime = activeAnime, let episode = pendingEpisode else { return }
        let generation = playGeneration
        let client = client
        let episodeID = "\(anime.id):\(episode.episodeNumber)"
        // Only the first failure consumes the episode's switch. Subsequent
        // attempts in this same start stay bounded by the release list.
        let next = sourceRecovery.canTryAlternative || attempt > 1
            ? releaseAttempts.alternative(to: source, in: availableSources, attempt: attempt) : nil
        let selection: PlaybackSelection? = next == nil ? nil :
            (attempt == 1 && releaseAttempts.failed.isEmpty ? .automatic : .retry)
        activeSource = source
        pendingResume = position
        streamActivity = .preparing
        do {
            let task = Task { try await client.start(episodeID, source: source, alternate: selection) }
            preparation = task
            let playback = try await task.value
            guard generation == playGeneration else {
                try? await client.stop(playback.id)
                return
            }
            guard playback.sourceId == source.id, let url = try? SeikaiClient.resolve(playback.url) else {
                try? await client.stop(playback.id)
                throw SeikaiClientError.unavailable("Seikai returned an invalid playback address.")
            }
            let saved = Double(playback.positionMs) / 1000
            let resume = position ?? (saved > 5 ? saved : 0)
            pendingResume = resume
            preparation = nil
            sourceRecovery.finishRecoveryAttempt()
            let item = PlaybackItem(id: playback.id, mediaId: anime.id, animeTitle: anime.displayTitle,
                episodeNumber: episode.episodeNumber, episodeTitle: episode.resolvedTitle ?? "Episode \(episode.episodeNumber)",
                url: url, headers: client.headers, resumeTime: resume)
            writer = PlaybackWriter(client: client, playback: playback.id, episode: episodeID)
            autoNext.resetForNewEpisode()
            continuity.resetForNewEpisode()
            metrics.urlResolutionMs = Int(Date().timeIntervalSince(began) * 1000)
            metrics.startupTTFFMs = nil
            activeItem = item
            engine.setRate(playbackRate)
            if let playStarted {
                preparingMs = Int((ProcessInfo.processInfo.systemUptime - playStarted) * 1000)
            }
            transitionAudio.recheckRoute()
            loudness.start(.init(file: "\(source.id)/\(episodeID)", series: "\(anime.id)"),
                           file: .init(url: item.url, headers: item.headers, length: playback.length, etag: playback.etag), on: engine)
            engine.load(url: item.url, headers: item.headers, startTime: item.resumeTime,
                        length: playback.length, etag: playback.etag, startPaused: pauseOnLoad)
            isStartingStream = false
            if pauseOnLoad && !engine.pauseRequested { engine.pause() }
            startPlaybackMonitor()
        } catch {
            guard generation == playGeneration else { return }
            preparation = nil
            if let failure = error as? SeikaiClientError, failure.canTryAnotherRelease {
                if case .httpError(let code, _) = failure, code == 404 || code == 422 {
                    availableSources.removeAll { $0.id == source.id }
                    activeSource = nil
                }
                if !sourceRecovery.isManuallySelectedSource { releaseAttempts.recordFailure(source) }
                if let next, attempt > 1 || sourceRecovery.tryAlternative() {
                    recoveryNotice = "Trying \(next.title)"
                    await open(next, position: position, attempt: attempt + 1, began: began)
                    return
                }
            }
            isStartingStream = false
            playerPresentationError = SeikaiClientError.viewerMessage(for: error, host: client.host)
            reportPlay()
        }
    }

    func retryLastPlay() async {
        guard let anime = activeAnime, !isStartingStream else { return }
        if activeItem == nil, !sourceRecovery.isManuallySelectedSource,
           !releaseAttempts.failed.isEmpty, canChangeSource {
            sourceRecovery = StallRecoveryController()
            if let next = releaseAttempts.untried(in: availableSources) {
                recoveryNotice = "Trying \(next.title)"
                await switchToSource(next, manual: false)
            } else {
                // A new lookup may offer a release that was missing on the first Play.
                beginPlayback(paused: pauseOnLoad)
                activeSource = nil
                availableSources = []
                isLoadingSources = false
                recoveryNotice = nil
                playerPresentationError = nil
                await findAndOpen(position: pendingResume)
            }
            return
        }
        if let activeSource, activeItem != nil || pendingResume != nil || sourceRecovery.isManuallySelectedSource {
            await switchToSource(activeSource, manual: sourceRecovery.isManuallySelectedSource)
        } else {
            await play(anime: anime, episode: pendingEpisode, queue: activeEpisodeQueue, fromBeginning: startsFromBeginning)
        }
    }

    public func advanceToNextEpisodeInPlace() async {
        guard let anime = activeAnime, let episode = nextEpisodeInQueue, !isStartingStream else { return }
        lastAdvanceStartedAt = Date()
        await play(anime: anime, episode: episode, queue: activeEpisodeQueue)
    }

    private func savePosition() {
        guard let writer, let confirmed = engine.confirmedTime else { return }
        writer.save(position: confirmed, duration: engine.displayDuration,
                    ended: engine.endReason == .verifiedAudioVideoEnd)
    }

    private func finishPlayback() {
        sourceLookup?.cancel()
        sourceLookup = nil
        preparation?.cancel()
        preparation = nil
        monitorTask?.cancel()
        skipTask?.cancel()
        skipTask = nil
        loadedSkips = nil
        savePosition()
        if let writer {
            let latest = writer.finish()
            closing = Task { [closing] in
                await closing?.value
                await latest.value
            }
            self.writer = nil
        }
        loudness.stop()
        if activeItem != nil { engine.stop() }
        activeItem = nil
    }

    public func closePlayer() {
        playStarted = nil
        pendingResume = nil
        releaseAttempts = ReleaseAttempts()
        playGeneration += 1
        finishPlayback()
        activeAnime = nil
        pendingEpisode = nil
        activeEpisodeQueue = []
        availableSources = []
        activeSource = nil
        sourcesError = nil
        isLoadingSources = false
        isStartingStream = false
        playerPresentationError = nil
        recoveryNotice = nil
        isUserScrubbing = false
        isSourcePickerOpen = false
        isAutoNextHeld = false
        lastAdvanceStartedAt = nil
        sourceRecovery = StallRecoveryController()
        guard isConnected else { closing = nil; return }
        updateCatalogVisibility()
        historyRefresh = Task { [weak self, client, closing] in
            await closing?.value
            guard let self, self.client === client else { return }
            await self.refreshAll()
        }
    }

    /// Keep the original Play clock through automatic fallback. The engine
    /// supplies its restart time independently of the monitor's polling interval.
    private func reportPlay(firstFrame: Int? = nil) {
        guard let started = playStarted else { return }
        playStarted = nil
        let elapsed = firstFrame.map { preparingMs + $0 } ?? Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        let resumed = (activeItem?.resumeTime ?? 0) > 0
        Task { [client] in await client.reportStartup(elapsed: elapsed, media: firstFrame, resumed: resumed) }
    }

    private func startPlaybackMonitor() {
        monitorTask?.cancel()
        let generation = playGeneration
        monitorTask = Task { [weak self] in
            var requested: SkipRequest?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, generation == self.playGeneration, !Task.isCancelled else { return }
                let engine = self.engine
                self.loudness.update(engine)
                if let ttff = engine.ttffMs, self.metrics.startupTTFFMs == nil {
                    self.metrics.startupTTFFMs = ttff
                    // An unlabeled manual release can supply its height once
                    // decoded. Never learn a new preference from fallback.
                    if self.sourceRecovery.isManuallySelectedSource, self.activeSource?.videoResolution == nil,
                       (100...9999).contains(engine.videoHeight) {
                        self.preferredResolution = "\(engine.videoHeight)p"
                    }
                    self.reportPlay(firstFrame: ttff)
                    if let started = self.lastAdvanceStartedAt {
                        self.metrics.lastNextTransitionMs = Int(Date().timeIntervalSince(started) * 1000)
                        self.lastAdvanceStartedAt = nil
                    }
                }
                let now = Date().timeIntervalSince1970
                if requested != self.skipRequest {
                    requested = self.skipRequest
                    self.skipTask?.cancel()
                    self.loadedSkips = nil
                    // Even with skip buttons disabled, a successor needs the
                    // final credits marker to offer Play Next at the right time.
                    if let requested, self.skipMode != .off || self.nextEpisodeInQueue != nil {
                        self.skipTask = Task { [weak self, client = self.client] in
                            let marks = await client.playbackSkips(playback: requested.playback, durationMs: requested.durationMs)
                            guard !Task.isCancelled, self?.skipRequest == requested else { return }
                            self?.loadedSkips = (requested, marks)
                        }
                    }
                }
                if let confirmed = engine.confirmedTime,
                   self.continuity.shouldSave(currentTime: confirmed, duration: engine.displayDuration,
                                              nowWallTime: now, endReason: engine.endReason) {
                    self.savePosition()
                }
                let action: StallRecoveryController.Action
                if case .failed = engine.status {
                    self.autoNext.resetForNewEpisode()
                    if self.isSourcePickerOpen { continue }
                    action = self.sourceRecovery.tryAlternative() ? .switchToAlternativeSource : .surfaceManualSourcePicker
                } else {
                    action = self.sourceRecovery.evaluate(now: now, status: engine.status,
                        isPaused: engine.isPaused, isScrubbing: self.isUserScrubbing, isSeeking: engine.isSeeking,
                        eofReached: engine.eofReached, bufferingPercent: engine.bufferingPercent,
                        supportsSourceSwitching: !self.isSourcePickerOpen,
                        openingBytes: engine.isAwaitingFirstFrame ? engine.receivedBytes : nil,
                        hasAlternative: engine.isAwaitingFirstFrame &&
                            self.releaseAttempts.untried(in: self.availableSources, excluding: self.activeSource) != nil)
                }
                if action != .none {
                    let replacement: Release?
                    switch action {
                    case .retryCurrentSource: replacement = self.activeSource
                    case .switchToAlternativeSource:
                        replacement = self.releaseAttempts.replaceFailedStream(self.activeSource, in: self.availableSources)
                    default: replacement = nil
                    }
                    if let replacement {
                        self.recoveryNotice = "Trying \(replacement.title)"
                        Task { @MainActor in
                            guard generation == self.playGeneration else { return }
                            await self.switchToSource(replacement, manual: false)
                        }
                        return
                    }
                    self.sourceRecovery.finishRecoveryAttempt(exhausted: true)
                    self.reportPlay()
                    if case .failed = engine.status {
                        self.loudness.stop()
                        return
                    }
                }
                let previous = self.autoNext.state
                self.autoNext.update(currentTime: engine.confirmedTime ?? 0, duration: engine.displayDuration,
                    isPaused: engine.isPaused || !engine.positionConfirmed || engine.status != .playing,
                    eofReached: engine.eofReached, hasNextEpisode: self.nextEpisodeInQueue != nil,
                    autoPlayEnabled: self.autoPlayNextEnabled && !engine.pauseRequested, endReason: engine.endReason,
                    isHeld: self.isAutoNextHeld || self.backgrounded || self.isUserScrubbing || engine.isSeeking || engine.status == .buffering,
                    creditsStart: self.finalCreditsStart, autoSkipEnabled: self.skipMode == .auto,
                    playbackRate: Double(engine.rate))
                if self.autoNext.state == .advancing, previous != .advancing {
                    // Opening the next episode cancels this monitor. Start the new
                    // request outside it and check that the old stream still owns it.
                    Task { @MainActor in
                        guard generation == self.playGeneration else { return }
                        self.transitionAudio.recheckRoute()
                        guard !self.autoNext.cancelIfInterrupted(self.engine.endReason),
                              self.autoNext.state == .advancing else { return }
                        guard !self.engine.pauseRequested, !self.backgrounded else {
                            self.autoNext.dismiss()
                            return
                        }
                        await self.advanceToNextEpisodeInPlace()
                    }
                }
            }
        }
    }
}
