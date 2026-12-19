import SwiftUI

/// Full-screen player: the shared player (TVPlayerKit's `PlayerScreen`) over Seikai's playback, with
/// Seikai's own Episodes and Change Source panels.
struct PlayerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.displayScale) private var displayScale
    @State private var session: SeikaiPlayerSession?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session {
                PlayerScreen(session: session) { panel, model in
                    switch panel {
                    case .episodes:
                        EpisodesPanel(model: model).environment(appState)
                    case .sources:
                        SourcesPanel(model: model).environment(appState)
                    case .options, .custom:
                        EmptyView()
                    }
                } overlay: { model in
                    Color.clear
                        .allowsHitTesting(false)
                        .onAppear { session.controls = model }
                        .onChange(of: session.episodeLabel) { model.syncNowPlaying() }
                }
                .environment(\.tvArtwork, artwork)
                .environment(\.tvAccent, Theme.accent)
                #if os(macOS)
                .environment(\.playerHost, MacPlayerHost.provider)
                #endif
            }
        }
        .onAppear {
            if session == nil { session = SeikaiPlayerSession(app: appState) }
        }
    }

    /// The player's stills and backdrops through Seikai's downsampling image cache.
    private var artwork: TVArtworkProvider {
        let anime = appState.activeAnime
        let current = appState.pendingEpisode
        let next = appState.nextEpisodeInQueue
        let thumbnail = ArtworkSize.thumbnail(scale: displayScale)
        return TVArtworkProvider(id: "seikai-\(anime?.id ?? 0)") { request in
            let episode = request.artwork.url == next?.thumbnailURL ? next : current
            let pixels = request.artwork.isStill ? max(thumbnail, request.maxPixelSize) : request.maxPixelSize
            return AnyView(Artwork(url: request.artwork.url, maxPixelSize: pixels,
                                   tintHex: request.artwork.tintHex, placeholderSymbol: request.placeholderSymbol,
                                   episodeNumber: request.artwork.isStill ? episode?.episodeNumber : nil))
        }
    }
}

/// Seikai's playback as the shared player sees it.
@MainActor
final class SeikaiPlayerSession: PlayerSession {
    let app: AppState
    weak var controls: PlayerUIModel?

    init(app: AppState) {
        self.app = app
    }

    var engine: any PlayerEngine { app.engine }

    var playingItemID: String? { app.activeItem?.id }
    /// The item ID includes the stream URL; a source change is still the same episode.
    var playingEpisodeID: String? { app.activeItem.map { "\($0.mediaId)-\($0.episodeNumber)" } }

    var episodeLabel: String? { app.pendingEpisode.map(app.episodeTitles.label) ?? app.activeItem?.episodeTitle }

    var playingTitles: PlayerTitles? {
        guard let item = app.activeItem else { return nil }
        let details = [app.activeSource?.originLabel].compactMap { $0 } + app.engine.streamDetails
        return PlayerTitles(title: item.animeTitle, subtitle: episodeLabel,
                            detail: details.isEmpty ? nil : details.joined(separator: " · "))
    }

    var startingTitles: PlayerTitles {
        PlayerTitles(title: app.activeAnime?.displayTitle, subtitle: episodeLabel)
    }

    /// "Northern Skies  ·  E5"
    var errorContext: String? {
        if let item = app.activeItem {
            return "\(item.animeTitle)  ·  E\(item.episodeNumber)"
        }
        let parts = [app.activeAnime?.displayTitle, app.pendingEpisode.map { "E\($0.episodeNumber)" }]
        let text = parts.compactMap { $0 }.joined(separator: "  ·  ")
        return text.isEmpty ? nil : text
    }

    var backdrop: TVArtwork? {
        let anime = app.activeAnime
        let still = app.pendingEpisode?.thumbnailURL
        guard let url = still ?? anime?.bannerImage ?? anime?.coverImage?.best else { return nil }
        return TVArtwork(url: url, tintHex: anime?.coverImage?.color, isStill: still != nil)
    }

    var isStartingStream: Bool { app.isStartingStream }

    var loadingStatus: PlaybackWaitStatus {
        .starting(app.streamActivity, isOpeningVideo: !app.isStartingStream && app.activeItem != nil)
    }

    var bufferingStatus: PlaybackWaitStatus {
        .buffering(app.streamActivity, cachePercent: app.engine.bufferingPercent)
    }

    var statsLine: String? {
        guard app.showPlaybackStatsOverlay, app.activeItem != nil else { return nil }
        var parts = [app.engine.engineName]
        if let size = app.engine.videoDimensions { parts.append(size) }
        if let ms = app.metrics.urlResolutionMs { parts.append("stream \(ms) ms") }
        if let ms = app.metrics.startupTTFFMs { parts.append("first frame \(ms) ms") }
        if let ms = app.metrics.lastNextTransitionMs { parts.append("next \(ms) ms") }
        return parts.joined(separator: "  ·  ")
    }

    var errorMessage: String? {
        if let error = app.playerPresentationError { return error }
        if case .failed = app.engine.status {
            if app.engine.endReason == .networkInterruption {
                return "Playback was interrupted before the episode finished. Check that the server is reachable, then try again."
            }
            return "The player couldn't open this video. Check that the server is reachable, then try again."
        }
        return nil
    }

    /// The engine's own wording, shown small under the message so a failure on the TV can be diagnosed.
    var errorDetail: String? {
        guard app.playerPresentationError == nil, case .failed(let detail) = app.engine.status,
              !detail.isEmpty else { return nil }
        return detail
    }

    func retry() {
        // A confirmed mismatch retired the manual choice. Only the viewer may replace it.
        if app.sourceRecovery.isManuallySelectedSource, app.activeSource == nil {
            controls?.requestChangeSource(from: .error)
            return
        }
        Task { await app.retryLastPlay() }
    }

    var canChangeSource: Bool { app.canChangeSource }
    var sourceRecoveryExhausted: Bool { app.sourceRecovery.isExhausted }
    var recoveryNotice: String? { app.recoveryNotice }

    func sourcesPanelOpened() {
        guard !app.isLoadingSources else { return }
        Task { await app.loadSourcesForCurrentEpisode() }
    }

    var hasEpisodes: Bool { !app.activeEpisodeQueue.isEmpty }

    var upNext: PlayerUpNext? {
        guard let next = app.nextEpisodeInQueue else { return nil }
        let anime = app.activeAnime
        return PlayerUpNext(
            title: app.episodeTitles.label(for: next),
            shortLabel: "E\(next.episodeNumber)",
            artwork: TVArtwork(url: next.thumbnailURL,
                               tintHex: anime?.coverImage?.color, isStill: next.thumbnailURL != nil),
            backHint: app.skipMode == .auto && app.autoPlayNextEnabled && app.finalCreditsStart != nil && !engine.eofReached
                ? "Back to watch credits" : "Back to dismiss"
        )
    }

    var previousShortLabel: String? { app.previousEpisodeTarget.map { "E\($0.episodeNumber)" } }
    func playNext() { Task { await app.advanceToNextEpisodeInPlace() } }
    func playPreviousOrRestart() { Task { await app.previousEpisodeOrRestart() } }

    var autoNextPhase: PlayerAutoNextPhase {
        switch app.autoNext.state {
        case .idle, .offered: .idle
        case .countdown(let seconds): .countdown(secondsRemaining: seconds)
        case .dismissed: .dismissed
        case .advancing: .advancing
        }
    }

    var upNextOffered: Bool? { app.autoNext.state == .offered || engine.eofReached }

    /// The player counts episodes that started by themselves and asks at the Up Next countdown.
    var stillWatchingAfter: Int? { app.stillWatchingLimit > 0 ? app.stillWatchingLimit : nil }
    func autoNextRewound() { app.autoNext.rewound() }
    func autoNextSeekSent() { app.autoNext.seekSent() }
    func autoNextRewindCancelled() { app.autoNext.rewindCancelled() }
    func dismissAutoNext() { app.autoNext.dismiss() }
    func autoNextHeldChanged(_ held: Bool) { app.isAutoNextHeld = held }

    var skipMode: PlayerSkipMode {
        switch app.skipMode {
        case .off: .off
        case .button: .button
        case .auto: .auto
        }
    }
    var skipSegments: [PlayerSkipSegment] { app.skipSegments }

    var quality: PlayerQuality? { app.releaseQualities.menu(preferred: app.preferredResolution) }

    func selectQuality(id: String?) {
        guard let item = playingItemID, let source = app.selectQuality(id) else { return }
        controls?.finishPanelChoice()
        Task {
            guard playingItemID == item else { return }
            await app.switchToSource(source, manual: true)
        }
    }

    var channelChangesEpisode: Bool { app.channelChangesEpisode }
    var colorKeysEnabled: Bool { app.colorKeysEnabled }
    var playbackRate: Float { app.playbackRate }
    func setPlaybackRate(_ rate: Float) { app.setPlaybackRate(rate) }

    func noteViewerActivity() {}
    func closePlayer() { app.closePlayer() }
    /// Automatic recovery pauses while the viewer browses sources.
    func sourcesPanelVisibilityChanged(_ isOpen: Bool) { app.isSourcePickerOpen = isOpen }
    /// Scrubbing never counts toward stall recovery.
    func scrubbingChanged(_ isScrubbing: Bool) { app.isUserScrubbing = isScrubbing }

    func activateRemoteCommands(_ handler: @escaping @MainActor (RemoteCommand) -> Void) {
        NowPlayingCoordinator.shared.activate { command, _ in handler(command) }
    }

    func deactivateRemoteCommands() { NowPlayingCoordinator.shared.deactivate() }

    func updateNowPlaying(currentTime: Double, duration: Double, isPlaying: Bool) {
        guard let item = app.activeItem, let episodeLabel else { return }
        NowPlayingCoordinator.shared.updateNowPlaying(
            animeTitle: item.animeTitle,
            episodeTitle: episodeLabel,
            currentTime: currentTime,
            duration: duration,
            isPlaying: isPlaying,
            rate: app.playbackRate
        )
    }

    func setKeepAwake(_ awake: Bool) { NowPlayingCoordinator.shared.setKeepAwake(awake) }
    func playbackDidStart() { NowPlayingCoordinator.shared.reassertAudioSession() }
}

// MARK: - Panels

private struct SourcesPanel: View {
    let model: PlayerUIModel
    @Environment(AppState.self) private var appState
    @FocusState private var focus: String?

    private var episodeSummary: String {
        let ep = appState.pendingEpisode?.episodeNumber ?? appState.activeItem?.episodeNumber
        let count = appState.availableSources.count
        var parts: [String] = []
        if let ep { parts.append("E\(ep)") }
        if count > 0 { parts.append(count == 1 ? "1 release" : "\(count) releases") }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Change Source")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                    if !episodeSummary.isEmpty {
                        Text(episodeSummary)
                            .font(.system(size: 23, weight: .medium))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                }

                Spacer(minLength: 16)

                Button {
                    Task { await appState.loadSourcesForCurrentEpisode() }
                } label: {
                    Label(appState.isLoadingSources ? "Refreshing…" : "Refresh", systemImage: "arrow.clockwise")
                }
                .tvButtonStyle(TVPillButtonStyle())
                .focused($focus, equals: "refresh")
                .accessibilityIdentifier("player.sources.refresh")
            }

            if appState.isLoadingSources && appState.availableSources.isEmpty {
                HStack(spacing: 16) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.85)
                    Text("Searching releases…")
                        .font(.system(size: 27, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .frame(maxWidth: .infinity, minHeight: 200, alignment: .center)
            } else if appState.sourcesError != nil || appState.availableSources.isEmpty {
                Text(appState.sourcesError ?? "No releases found for this episode.")
                    .font(.system(size: 25))
                    .foregroundStyle(.white.opacity(0.76))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: appState.availableSources.isEmpty ? 200 : 0)
            }
            if !appState.availableSources.isEmpty {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 12) {
                        ForEach(appState.availableSources) { source in
                            Button {
                                model.finishPanelChoice()
                                Task { await appState.switchToSource(source, manual: true) }
                            } label: {
                                SourceRowLabel(source: source, isCurrent: appState.isCurrentSource(source))
                                    .padding(.vertical, 16)
                            }
                            // The kit's row: on focus only the platter lifts, so the text stays put.
                            .tvButtonStyle(TVRowButtonStyle(multiline: true))
                            .focused($focus, equals: "src-\(source.id)")
                            .accessibilityIdentifier("player.source.row.\(source.id)")
                        }
                    }
                    // Room inside the clip for the focused row's lift (12 pt each side, 4 pt above and below).
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .scrollIndicators(.never)
                // Clipped: a long list scrolls inside the panel instead of drawing past it over the video.
                .frame(maxHeight: 420)
                .padding(.horizontal, -14)
            }
        }
        .padding(36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .padding(.horizontal, TVStyle.edge)
        .padding(.bottom, 58)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.sourcesPanel")
        .onAppear { focus = preferredFocusID }
        .onChange(of: appState.availableSources.map(\.id)) { _, ids in
            if !ids.contains(where: { focus == "src-\($0)" }) {
                focus = preferredFocusID
            }
        }
        .onChange(of: appState.isLoadingSources) { _, loading in
            if !loading && (focus == nil || focus == "refresh") {
                focus = preferredFocusID
            }
        }
        .defaultFocus($focus, preferredFocusID, priority: .userInitiated)
    }

    private var preferredFocusID: String {
        // Select should switch away from a stalled stream when an alternative exists.
        let sources = appState.availableSources
        let preferred = sources.first { !appState.isCurrentSource($0) } ?? sources.first
        return preferred.map { "src-\($0.id)" } ?? "refresh"
    }
}

private struct SourceRowLabel: View {
    let source: Release
    let isCurrent: Bool
    @Environment(\.tvRowIsFocused) private var isFocused

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(source.title)
                    .font(.system(size: 25, weight: .semibold))
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                if let origin = source.originLabel {
                    Text(origin)
                        .font(.system(size: 22, weight: .medium))
                        .opacity(0.78)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isFocused ? Color.black : Color.white)

            Spacer(minLength: 16)

            if isCurrent {
                Label("Current", systemImage: "checkmark")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.white : Color.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(isFocused ? Color.black : Color.white))
                    .fixedSize()
            }
        }
    }
}

/// The show's episodes as a row of cards, opening on the playing one. Up closes it back to the player.
private struct EpisodesPanel: View {
    let model: PlayerUIModel
    @Environment(AppState.self) private var appState

    private static let thumb = CGSize(width: 336, height: 189)
    /// Top inset + artwork + caption + room below for the focused artwork to grow.
    private static let rowHeight: CGFloat = 28 + thumb.height + 14 + 62 + 34

    var body: some View {
        let current = appState.activeItem?.episodeNumber
        let mediaId = appState.activeAnime?.id ?? 0
        PlayerEpisodesRow(
            model: model,
            heading: appState.activeAnime?.displayTitle ?? "Episodes",
            items: appState.activeEpisodeQueue,
            currentID: appState.activeEpisodeQueue.first { $0.episodeNumber == current }?.id,
            height: Self.rowHeight,
            onSelect: { episode in
                Task { await appState.jumpToEpisodeNumber(episode.episodeNumber) }
            }
        ) { episode in
            let isCurrent = episode.episodeNumber == current
            let fraction = isCurrent ? nil : appState.watchedFraction(mediaId: mediaId, episodeNumber: episode.episodeNumber)
            let minutes = appState.minutesLeft(mediaId: mediaId, episodeNumber: episode.episodeNumber)
            let completed = appState.library.isCompleted(mediaId: mediaId, episodeNumber: episode.episodeNumber)
            EpisodeCardLabel(
                episode: episode,
                tintHex: appState.activeAnime?.coverImage?.color,
                title: appState.episodeTitles.label(for: episode),
                subtitle: isCurrent ? "Now playing" : minutes.map { "\($0) min left" },
                progress: fraction,
                isWatched: !isCurrent && completed,
                badge: isCurrent ? "Now Playing" : nil,
                size: Self.thumb
            )
        }
    }
}
