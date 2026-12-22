import SwiftUI

/// One spotlight slot at the top of Home: a show, and the episode to resume when there is one.
struct HeroItem: Identifiable, Equatable {
    let anime: BaseAnime
    let episode: AnimeEpisode?
    var id: Int { anime.id }
}

/// Home combines Continue Watching and the viewer's plans with shelves shared with Discover.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openShow) private var openShow
    /// The show in the spotlight. Kept by id so it stays put when Continue Watching reorders.
    @State private var heroID: Int?
    @State private var heroHasFocus = false
    @State private var heroShouldClaimFocus = true
    @State private var isScrolledDown = false
    @FocusState private var focusedContinueID: Int?
    /// A Top Shelf link's show couldn't be loaded; Home says so for a few seconds instead of doing nothing.
    @State private var linkNotFound = false

    private var continueWatching: [AnimeEpisode] {
        appState.continueWatchingEpisodes.filter { $0.baseAnime != nil }
    }

    private var heroItems: [HeroItem] {
        let resumable = continueWatching.prefix(8).compactMap { ep in
            ep.baseAnime.map { HeroItem(anime: $0, episode: ep) }
        }
        if !resumable.isEmpty { return resumable }
        return appState.discovery.trending.prefix(5).map { HeroItem(anime: $0, episode: nil) }
    }

    /// How long the spotlight rests on a show before moving to the next one.
    static let heroDwell: Duration = .seconds(20)

    /// Everything that restarts the spotlight's clock. It only advances after a full, undisturbed dwell
    /// with the spotlight on screen and focus away from it (in practice: resting on the tab bar).
    private struct HeroClock: Equatable {
        var shows: [Int]
        var current: Int?
        var isIdle: Bool
    }

    private func heroClock(for items: [HeroItem]) -> HeroClock {
        HeroClock(
            shows: items.map(\.id),
            current: heroID,
            isIdle: appState.libraryPhase == .loaded && appState.selectedTab == .home
                && !heroHasFocus && focusedContinueID == nil && !isScrolledDown
                && !appState.isPlayerPresented && openShow.openPages == 0
        )
    }

    var body: some View {
        Group {
            switch appState.libraryPhase {
            case .failed(let message) where appState.library.isEmpty:
                TVStateMessage(
                    symbol: "wifi.exclamationmark",
                    title: "Can't Load Your Library",
                    message: message,
                    actionTitle: "Try Again",
                    action: { Task { await appState.refreshAll() } }
                )
            case .idle, .loading:
                // Nothing is drawn from a half-loaded library: the page appears once, complete.
                loadingSkeleton
            default:
                if appState.library.isEmpty && appState.discovery.shelves.isEmpty
                    && appState.discovery.phase != .loading {
                    TVStateMessage(
                        symbol: "sparkles.tv",
                        title: "Nothing to Watch Yet",
                        message: "Find a show in Discover and add it to your list.",
                        actionTitle: "Open Discover",
                        action: { appState.selectedTab = .discover }
                    )
                } else {
                    content
                }
            }
        }
        .background(Theme.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { ContinueWatchingFeedback(tab: .home) }
        // A `seikai://` link (or the `--ui-detail` hook): open the show once Home is connected and on screen.
        .task(id: "\(appState.debugDetailMediaId ?? 0)-\(appState.isConnected)-\(appState.libraryPhase)") {
            guard let id = appState.debugDetailMediaId else { return }
            if case .failed = appState.libraryPhase {
                // The library couldn't load, so the link can't open; Home already says so. Drop it.
                appState.debugDetailMediaId = nil
                return
            }
            guard appState.isConnected, appState.libraryPhase == .loaded else { return }
            let anime = await appState.showForPendingLink()
            guard !Task.isCancelled, appState.debugDetailMediaId == id else { return }
            // Consumed either way: a link the server can't resolve must not stay pending, since a pending
            // link keeps the Mac's tab bar from switching pages.
            appState.debugDetailMediaId = nil
            guard let anime else {
                // Briefly, below any lasting notice: the server didn't answer or didn't know the show.
                linkNotFound = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(8))
                    linkNotFound = false
                }
                return
            }
            appState.selectedTab = .home
            openShow(anime)
        }
    }

    // MARK: Content

    private var content: some View {
        let items = heroItems
        let position = items.firstIndex { $0.id == heroID } ?? 0
        let clock = heroClock(for: items)
        return ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: TVStyle.shelfGap) {
                if !items.isEmpty {
                    let item = items[position]
                    HeroView(
                        item: item,
                        pageCount: items.count,
                        pageIndex: position,
                        hasFocus: $heroHasFocus,
                        claimsFocus: $heroShouldClaimFocus,
                        onDetails: { openShow(item.anime) }
                    )
                    .padding(.bottom, -TVStyle.shelfGap + 12)
                }

                if let notice {
                    NoticeRow(symbol: notice.symbol, text: notice.text)
                }

                if !continueWatching.isEmpty {
                    TVShelf("Continue Watching") {
                        ForEach(continueWatching) { episode in
                            if let id = episode.baseAnime?.id {
                                ContinueWatchingCard(episode: episode)
                                    .tvFocused($focusedContinueID, equals: id)
                            }
                        }
                    }
                }

                discoveryShelf(.airing) { Format.score($0.meanScore) }
                discoveryShelf(.trending, ranked: true) { Format.score($0.meanScore) }
                discoveryShelf(.bestOfLastSeason) { Format.score($0.meanScore) }

                if !planning.isEmpty {
                    PosterShelf(title: "Planning", items: planning) { anime in
                        Format.metadata(for: anime, includeEpisodes: false).prefix(2).joined(separator: "  ·  ")
                    }
                }

                moreInDiscover
            }
            .padding(.bottom, 80)
        }
        .scrollIndicators(.never)
        .ignoresSafeArea(edges: [.top, .horizontal])
        // The spotlight describes whichever Continue Watching card has focus.
        .onChange(of: focusedContinueID) { _, id in
            RemoteFocusTrace.note("home.continue focus=\(id.map(String.init) ?? "nil")")
            guard let id else { return }
            heroShouldClaimFocus = false
            guard clock.shows.contains(id), id != clock.shows[position] else { return }
            withAnimation(.easeInOut(duration: 0.45)) { heroID = id }
        }
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 120 } action: { _, scrolled in
            isScrolledDown = scrolled
        }
        // Lives with the page: opening a show or another tab stops the clock, coming back restarts it.
        .task(id: clock) {
            guard clock.isIdle, clock.shows.count > 1 else { return }
            try? await Task.sleep(for: Self.heroDwell)
            guard !Task.isCancelled, clock == heroClock(for: heroItems) else { return }
            withAnimation(.easeInOut(duration: 0.8)) {
                heroID = clock.shows[(position + 1) % clock.shows.count]
            }
        }
    }

    private var planning: [BaseAnime] {
        Array(appState.library.entries(withStatus: "PLANNING").compactMap(\.media).prefix(30))
    }

    /// A row shared with Discover. While the catalogue is still loading the row's space is held by a
    /// placeholder, so rows below it don't jump when it arrives.
    @ViewBuilder
    private func discoveryShelf(
        _ kind: DiscoverShelfKind, ranked: Bool = false, subtitle: @escaping (BaseAnime) -> String?
    ) -> some View {
        if let shelf = appState.discovery.shelf(kind) {
            PosterShelf(title: shelf.title, items: shelf.items, ranked: ranked, subtitle: subtitle)
        } else if appState.discovery.phase == .idle ||
                    (appState.discovery.pending.contains(kind) && appState.discovery.failures[kind] == nil) {
            TVShelfSkeleton(size: TVStyle.posterSize, count: 7, captionHeight: 124)
        }
    }

    private var moreInDiscover: some View {
        Button {
            appState.selectedTab = .discover
        } label: {
            HStack(spacing: 14) {
                Text("More in Discover")
                Image(systemName: "chevron.right")
                    .font(.system(size: 24, weight: .bold))
            }
        }
        .tvButtonStyle(TVPillButtonStyle())
        .padding(.horizontal, TVStyle.edge)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvFocusSection()
    }

    private var notice: (symbol: String, text: String)? {
        if let error = appState.refreshError {
            return ("wifi.exclamationmark", error)
        }
        if appState.buildProfile.isExpiringSoon, let hours = appState.buildProfile.hoursRemaining {
            let when = hours <= 24 ? "in \(hours) hours" : "in \(appState.buildProfile.daysRemaining ?? 2) days"
            return ("clock.badge.exclamationmark", "This build expires \(when). Reinstall it from Xcode to keep watching.")
        }
        if linkNotFound {
            return ("exclamationmark.circle", "Couldn't open that show.")
        }
        return nil
    }

    /// Placeholders where the loaded page's rows will be, so nothing moves when it arrives: the first
    /// starts where Continue Watching does, under the hero (which takes back 32 pt of the gap below it).
    /// Anchored to the top, since the rows run past the bottom of the screen.
    private var loadingSkeleton: some View {
        Color.clear
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: TVStyle.shelfGap) {
                    Spacer().frame(height: HeroView.height - TVStyle.shelfGap + 12)
                    TVShelfSkeleton(size: TVStyle.thumbSize, count: 5)
                    TVShelfSkeleton(size: TVStyle.posterSize, count: 7)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .ignoresSafeArea()
    }
}

/// One quiet line for non-blocking problems.
struct NoticeRow: View {
    let symbol: String
    let text: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 25, weight: .medium))
            .foregroundStyle(TVStyle.textSecondary)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(TVStyle.surface, in: Capsule())
            .padding(.horizontal, TVStyle.edge)
    }
}

// MARK: - Hero

struct HeroView: View {
    @Environment(AppState.self) private var appState
    #if os(tvOS)
    @Environment(\.scenePhase) private var scenePhase
    private var readyForFocus: Bool { scenePhase == .active }
    #else
    // AppKit owns the Mac window, so appearance alone starts its focus request.
    private var readyForFocus: Bool { true }
    #endif
    let item: HeroItem
    let pageCount: Int
    let pageIndex: Int
    @Binding var hasFocus: Bool
    /// True until the spotlight has taken focus once: the app opens on its play button, not the tab bar.
    @Binding var claimsFocus: Bool
    let onDetails: () -> Void

    @FocusState private var focusedButton: HeroButton?
    private enum HeroButton { case play, details }
    /// Set when Episodes opens the show's page: Back from it returns to Episodes.
    @State private var returnsToDetails = false

    // Leave room for both the title and remaining time under the first row of thumbnails.
    static let height: CGFloat = 640

    private var anime: BaseAnime { item.anime }
    private var canPlay: Bool { item.episode != nil || anime.status == "FINISHED" || anime.status == "RELEASING" }

    private var minutesLeft: Int? {
        item.episode.flatMap { appState.minutesLeft(mediaId: anime.id, episodeNumber: $0.episodeNumber) }
    }

    private var playTitle: String {
        guard let episode = item.episode else { return QuickDetailCard.playTitle(for: anime, in: appState) }
        guard let minutesLeft else { return "Play E\(episode.episodeNumber)" }
        return "Resume E\(episode.episodeNumber)  ·  \(minutesLeft) min left"
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            HeroBackdrop(anime: anime, height: Self.height)

            VStack(alignment: .leading, spacing: 0) {
                Text(item.episode == nil ? "Trending Now" : "Continue Watching")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(TVStyle.textSecondary)
                    .padding(.bottom, 12)

                Text(anime.displayTitle)
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 4)
                    .padding(.bottom, 14)

                MetadataLine(parts: heroMetadata, font: .system(size: 26, weight: .medium))
                    .padding(.bottom, 16)

                if let synopsis {
                    Text(synopsis)
                        .font(.system(size: 27, weight: .regular))
                        .foregroundStyle(.white.opacity(0.80))
                        .lineLimit(2)
                        .lineSpacing(4)
                        .frame(maxWidth: 820, alignment: .leading)
                        .padding(.bottom, 30)
                }

                HStack(spacing: 24) {
                    if canPlay {
                        Button {
                            Task { await appState.play(anime: anime, episode: item.episode) }
                        } label: {
                            Label(playTitle, systemImage: "play.fill")
                        }
                        .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                        .tvFocused($focusedButton, equals: .play)
                        .remoteDefaultFocus()
                    }

                    Button {
                        returnsToDetails = true
                        onDetails()
                    } label: {
                        Text(canPlay ? "Episodes" : "Details")
                    }
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: !canPlay))
                    .tvFocused($focusedButton, equals: .details)

                    Spacer(minLength: 0)

                    if pageCount > 1 {
                        HStack(spacing: 9) {
                            ForEach(0..<pageCount, id: \.self) { index in
                                Capsule()
                                    .fill(index == pageIndex ? Color.white : Color.white.opacity(0.32))
                                    .frame(width: index == pageIndex ? 26 : 9, height: 9)
                            }
                        }
                        .accessibilityHidden(true)
                    }
                }
            }
            .id(anime.id)
            .transition(.opacity)
            .padding(.horizontal, TVStyle.edge)
            .padding(.bottom, 52)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .tvFocusSection()
        .task(id: readyForFocus) {
            // Cached Home can arrive before tvOS accepts focus. Don't reclaim it after navigation.
            guard claimsFocus, readyForFocus else { return }
            for delay in [0, 120, 120, 120] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard claimsFocus, focusedButton == nil, appState.selectedTab == .home,
                      !appState.isPlayerPresented else { return }
                focusedButton = canPlay ? .play : .details
            }
        }
        .onDisappear { claimsFocus = false }
        .onChange(of: focusedButton) { oldValue, newValue in
            hasFocus = newValue != nil
            if hasFocus { claimsFocus = false }
            // Arriving from the tab bar or a shelf always lands on the play button, whichever pill
            // happens to be geometrically closer. Coming back from the show's page is not arriving.
            if canPlay, oldValue == nil, newValue == .details, !returnsToDetails { focusedButton = .play }
            if newValue != nil { returnsToDetails = false }
        }
    }

    private var heroMetadata: [String] {
        if let episode = item.episode {
            var parts = [episode.numberedTitle]
            if let format = Format.mediaFormat(anime.format), anime.format != "TV" { parts.append(format) }
            if let genres = anime.genres?.prefix(2), !genres.isEmpty { parts.append(genres.joined(separator: ", ")) }
            return parts
        }
        var parts = Format.metadata(for: anime, includeEpisodes: false)
        if let genres = anime.genres?.prefix(2), !genres.isEmpty { parts.insert(genres.joined(separator: ", "), at: min(2, parts.count)) }
        return parts
    }

    private var synopsis: String? {
        let text = anime.description
        guard let text, !text.isEmpty else { return nil }
        return text.collapsingWhitespace()
    }
}

/// The shading over hero artwork: dark on the left for text, fading into the page at the bottom.
struct HeroScrim: View {
    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Theme.canvas.opacity(0.94), location: 0),
                    .init(color: Theme.canvas.opacity(0.72), location: 0.32),
                    .init(color: Theme.canvas.opacity(0.18), location: 0.62),
                    .init(color: .clear, location: 0.85),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.40), location: 0),
                    .init(color: .clear, location: 0.22),
                    .init(color: .clear, location: 0.42),
                    .init(color: Theme.canvas.opacity(0.80), location: 0.80),
                    .init(color: Theme.canvas, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

// MARK: - Continue Watching card

/// Outside the shelf so removing the last card still leaves a reachable Undo.
struct ContinueWatchingFeedback: View {
    @Environment(AppState.self) private var appState
    @FocusState private var undoFocused: Bool
    let tab: AppState.AppTab

    var body: some View {
        if appState.selectedTab == tab, appState.catalogVisible, let notice = appState.continueWatchingNotice {
            HStack(spacing: 32) {
                Text(notice.message)
                    .font(.system(size: 27, weight: .medium))
                    .lineLimit(2)
                if notice.removed != nil {
                    Button("Undo") { appState.dismissContinueWatchingNotice(notice, undo: true) }
                        .tvButtonStyle(TVPillButtonStyle())
                        .remoteFocused($undoFocused)
                        .task { undoFocused = true }
                }
            }
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .background(Theme.canvas)
            .tvFocusSection()
            .task(id: undoFocused) {
                guard !undoFocused else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                appState.dismissContinueWatchingNotice(notice)
            }
            .onDisappear { appState.dismissContinueWatchingNotice(notice) }
            .id(notice.id)
        }
    }
}

struct ContinueWatchingCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.showQuickDetail) private var showQuickDetail
    let episode: AnimeEpisode

    var body: some View {
        if let anime = episode.baseAnime {
            let minutesLeft = appState.minutesLeft(mediaId: anime.id, episodeNumber: episode.episodeNumber)
            Button {
                Task { await appState.play(anime: anime, episode: episode) }
            } label: {
                EpisodeCardLabel(
                    episode: episode,
                    tintHex: anime.coverImage?.color,
                    title: anime.displayTitle,
                    subtitle: minutesLeft.map { "E\(episode.episodeNumber)  ·  \($0) min left" } ?? episode.numberedTitle,
                    progress: appState.watchedFraction(mediaId: anime.id, episodeNumber: episode.episodeNumber)
                )
            }
            .tvButtonStyle(.borderless)
            .remoteMenuPreview(artwork: TVStyle.thumbSize, radius: TVStyle.cardRadius)
            .remotePlayPause {
                Task { await appState.play(anime: anime, episode: episode) }
            }
            .remoteContextMenu(actions(for: anime, resume: minutesLeft != nil))
        }
    }

    private func actions(for anime: BaseAnime, resume: Bool) -> [MenuAction] {
        var actions = [MenuAction(title: resume ? "Resume" : "Play", systemImage: "play.fill") {
            Task { await appState.play(anime: anime, episode: episode) }
        }]
        if resume {
            actions.append(MenuAction(title: "Play from Beginning", systemImage: "arrow.counterclockwise") {
                Task { await appState.play(anime: anime, episode: episode, fromBeginning: true) }
            })
        }
        actions.append(MenuAction(title: "Episodes & Details", systemImage: "list.bullet") { showQuickDetail.details(anime) })
        if appState.continueWatchingEdit == nil {
            let client = appState.client
            actions.append(MenuAction(title: "Remove from Continue Watching", systemImage: "minus.circle", isDestructive: true) {
                guard appState.client === client else { return }
                appState.removeFromContinueWatching(episode)
            })
        }
        return actions
    }
}
