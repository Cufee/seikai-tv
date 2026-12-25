import SwiftUI

struct AnimeDetailView: View {
    @Environment(AppState.self) private var appState
    let anime: BaseAnime

    @State private var entry: AnimeEntry?
    @State private var episodes: [AnimeEpisode] = []
    @State private var phase: LoadPhase = .loading
    @State private var selectedRange = 0
    @State private var didPickInitialRange = false
    @State private var showSynopsis = false
    @State private var choosingSource: AnimeEpisode?
    @State private var pendingPlay: (@MainActor () async -> Void)?
    @State private var scrolledEpisode: AnimeEpisode.ID?
    @State private var retryCount = 0
    @FocusState private var focus: FocusTarget?
    @State private var lastFocus: FocusTarget?
    @State private var didClaimFocus = false

    private enum FocusTarget: Hashable {
        case play, list, sources, synopsis, episode(Int), related(Int)
    }

    private var show: BaseAnime { entry?.media ?? anime }
    private var standaloneMovie: Bool {
        show.format == "MOVIE" && (episodes.isEmpty || (episodes.count == 1 && episodes.first?.episodeNumber == 1))
    }

    private var nextUp: AnimeEpisode? {
        appState.nextUpEpisode(mediaId: anime.id, entry: entry, episodes: episodes, anime: show)
    }

    /// Long shows are split into pages so a row never holds more than `chunk` cards.
    private var ranges: [Range<Int>] {
        let count = episodes.count
        let chunk = count <= 150 ? 25 : (count <= 500 ? 50 : 100)
        guard count > chunk + 5 else { return [0..<count] }
        return stride(from: 0, to: count, by: chunk).map { $0..<min($0 + chunk, count) }
    }

    private var visibleEpisodes: ArraySlice<AnimeEpisode> {
        guard ranges.indices.contains(selectedRange) else { return episodes[...] }
        return episodes[ranges[selectedRange]]
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 30) {
                header
                episodesSection
                if let entry {
                    relatedShelf("Other seasons", entry.otherSeasons)
                    relatedShelf("Movies, spin-offs & more", entry.otherMedia)
                }
            }
            .padding(.bottom, 80)
        }
        .scrollIndicators(.never)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .background(Theme.canvas.ignoresSafeArea())
        .hidesTabBar()
        #if os(tvOS)
        // tvOS only: on the Mac it re-applied whenever the binding passed through nil, so Right in the
        // episode row went up to Play. The Mac starts on Play through the task below.
        .defaultFocus($focus, nextUp == nil ? .list : .play)
        #endif
        .onChange(of: focus) { _, newValue in
            // Coming back up from the episode row lands on the play button, not whichever control is
            // nearest. Focus passes through nil between sections, so compare with the last real target.
            guard let newValue else { return }
            // Down from the synopsis lands on it too, not on whichever button sits under the text.
            let fromBelow: Bool = if case .episode = lastFocus { true } else { false }
            let secondary = newValue == .list || newValue == .sources
            if nextUp != nil, (fromBelow && (secondary || newValue == .synopsis)) || (lastFocus == .synopsis && secondary) {
                lastFocus = .play
                // Deferred a turn; skipped if focus moved on meanwhile (a quick second press).
                Task { @MainActor in if focus == newValue { focus = .play } }
            } else {
                lastFocus = newValue
            }
        }
        .task(id: "\(anime.id)-\(retryCount)-\(appState.isPlayerPresented)") {
            if !appState.isPlayerPresented { await load(quiet: entry != nil) }
        }
        .task {
            // Keep a real action focused while the episode list loads, even for upcoming shows.
            guard !didClaimFocus else { return }
            didClaimFocus = true
            if focus == nil { focus = nextUp == nil ? .list : .play }
        }
        .remoteSheet(isPresented: $showSynopsis) {
            SynopsisSheet(title: show.displayTitle, text: show.description ?? "")
        }
        .remoteCover(item: $choosingSource, onDismiss: {
            guard let play = pendingPlay else { return }
            pendingPlay = nil
            Task { await play() }
        }) { episode in
            let client = appState.client
            ReleasePicker(client: client, show: show, episode: episode, movie: standaloneMovie) { source, choices in
                if let source, client === appState.client {
                    // The player is another cover. Present it only after this one closes.
                    pendingPlay = appState.playAfterDismissal(anime: show, episode: episode, queue: episodes,
                                                              selection: (source, choices))
                }
                choosingSource = nil
            }
            .presentationBackground(.ultraThinMaterial)
        }
    }

    private func load(quiet: Bool = false) async {
        if !quiet { phase = .loading }
        // Where the viewer was when the refresh started (Back from the player). If they move before it
        // returns, the late result must not take their focus or scroll the row away from them.
        let focusAtStart = focus ?? lastFocus
        let rangeAtStart = selectedRange
        let (loadedEntry, loadedEpisodes) = await appState.loadAnimeEntry(mediaId: anime.id)
        if quiet { await appState.historyRefresh?.value }
        guard !Task.isCancelled else { return }
        guard let loadedEntry else {
            if !quiet { phase = .failed(appState.detailError ?? "Couldn't load this show.") }
            return
        }
        let viewerMoved = quiet && ((focus ?? lastFocus) != focusAtStart || selectedRange != rangeAtStart)
        entry = loadedEntry
        episodes = loadedEpisodes
        phase = .loaded
        if !episodes.isEmpty { appState.loadEpisodeTitles(for: anime.id) }
        if !quiet, nextUp != nil, focus == .list || focus == nil {
            focus = .play
        } else if nextUp == nil, !viewerMoved, focus == .play || focus == nil {
            focus = .list
        }
        if !viewerMoved, let target = nextUp, let index = episodes.firstIndex(where: { $0.id == target.id }),
           let rangeIndex = ranges.firstIndex(where: { $0.contains(index) }) {
            if !didPickInitialRange || quiet { selectedRange = rangeIndex }
            didPickInitialRange = true
            scrolledEpisode = target.id
            #if os(macOS)
            // The Mac ignores a position set before the row is laid out.
            Task {
                scrolledEpisode = nil
                try? await Task.sleep(for: .milliseconds(50))
                scrolledEpisode = target.id
            }
            #endif
            // Back from the player scrolls the row to the next episode; focus in the row goes with it, or it
            // would stay on the card just played, now off screen or on another page, with nothing lifted.
            if quiet, case .episode = focus ?? lastFocus {
                focus = .episode(target.episodeNumber)
            }
        }

        // Only the visible show follows a preview. Keep the existing focus and page.
        guard loadedEntry.freshness?.detailsPending == true else { return }
        let (freshEntry, freshEpisodes) = await appState.loadAnimeEntry(mediaId: anime.id, replacing: episodes)
        guard let freshEntry, !Task.isCancelled, !appState.isPlayerPresented else { return }
        entry = freshEntry
        episodes = freshEpisodes
        if !ranges.indices.contains(selectedRange) { selectedRange = max(0, ranges.count - 1) }
        if !freshEpisodes.isEmpty { appState.loadEpisodeTitles(for: anime.id) }
    }

    // MARK: Header

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            HeroBackdrop(anime: show, height: 640)

            VStack(alignment: .leading, spacing: 0) {
                Text(show.displayTitle)
                    .font(.system(size: 60, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 4)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier("show.title")

                MetadataLine(parts: Format.metadata(for: show) + [show.genres?.prefix(3).joined(separator: ", ") ?? ""])
                    .padding(.bottom, 16)

                if let description = show.description, !description.isEmpty {
                    Button { showSynopsis = true } label: {
                        Text(description.collapsingWhitespace())
                            .font(.system(size: 27))
                            .lineSpacing(4)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 900, alignment: .leading)
                    }
                    .tvButtonStyle(SynopsisButtonStyle())
                    .tvFocused($focus, equals: .synopsis)
                    .padding(.bottom, 26)
                }

                HStack(spacing: 24) {
                    if let target = nextUp { playButton(target) }
                    ListStatusMenu(mediaID: anime.id)
                        .tvFocused($focus, equals: .list)
                    if let target = nextUp {
                        Button { choosingSource = target } label: {
                            Label("Sources", systemImage: "server.rack")
                        }
                        .tvButtonStyle(TVPillButtonStyle())
                        .tvFocused($focus, equals: .sources)
                    }
                }
            }
            .padding(.horizontal, TVStyle.edge)
            .padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 640)
        .tvFocusSection()
    }

    private func playButton(_ target: AnimeEpisode) -> some View {
        let minutesLeft = appState.minutesLeft(mediaId: anime.id, episodeNumber: target.episodeNumber)
        let replay = standaloneMovie && (appState.library.isCompleted(mediaId: show.id, episodeNumber: target.episodeNumber)
            || appState.listStatus(for: show.id) == "COMPLETED")
        let resuming = appState.resumePosition(mediaId: show.id, episodeNumber: target.episodeNumber) > 0
        let verb = resuming ? "Resume" : (replay ? "Play Again" : "Play")
        let title = (episodes.count <= 1 ? verb : "\(verb) E\(target.episodeNumber)")
            + (minutesLeft.map { "  ·  \($0) min left" } ?? "")
        return Button {
            Task { await appState.play(anime: show, episode: target, queue: episodes, fromBeginning: replay && !resuming) }
        } label: {
            Label(title, systemImage: "play.fill")
        }
        .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
        .tvFocused($focus, equals: .play)
        .remoteDefaultFocus()
        .remoteContextMenu(standaloneMovie && resuming ? restartActions(target) : [])
    }

    // MARK: Episodes

    @ViewBuilder
    private var episodesSection: some View {
        switch phase {
        case .loading, .idle:
            TVShelfSkeleton(size: TVStyle.thumbSize, count: 5)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                Text("Episodes")
                    .font(TVStyle.shelfTitle)
                Text(message)
                    .font(.system(size: 27))
                    .foregroundStyle(TVStyle.textSecondary)
                Button("Try Again") { retryCount += 1 }
                    .tvButtonStyle(TVPillButtonStyle())
                    .padding(.top, 12)
            }
            .padding(.horizontal, TVStyle.edge)
        case .loaded:
            if episodes.isEmpty {
                Text(standaloneMovie ? "Not available yet" : (show.status == "NOT_YET_RELEASED" ? "Episodes appear here once this show starts airing." : "No episodes are listed for this title yet."))
                    .font(.system(size: 27))
                    .foregroundStyle(TVStyle.textSecondary)
                    .padding(.horizontal, TVStyle.edge)
            } else if !standaloneMovie {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 28) {
                        Text(episodes.count == 1 ? "Episode" : "Episodes")
                            .font(TVStyle.shelfTitle)
                            .foregroundStyle(.white)
                        if ranges.count > 1 {
                            ScrollView(.horizontal) {
                                TabsPicker(title: "Episodes", selection: $selectedRange, options: Array(ranges.indices)) { index in
                                    let first = episodes[ranges[index].lowerBound].episodeNumber
                                    let last = episodes[ranges[index].upperBound - 1].episodeNumber
                                    return "\(first)–\(last)"
                                }
                                .padding(.vertical, 20)
                            }
                            .scrollIndicators(.never)
                            .scrollClipDisabled()
                            .tvFocusSection()
                        }
                    }
                    .padding(.horizontal, TVStyle.edge)

                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: TVStyle.cardGap) {
                            ForEach(visibleEpisodes) { episode in
                                episodeCard(episode)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.top, 26)
                        .padding(.bottom, 34)
                    }
                    .contentMargins(.horizontal, TVStyle.edge, for: .scrollContent)
                    .scrollPosition(id: $scrolledEpisode, anchor: .leading)
                    .scrollIndicators(.never)
                    .scrollClipDisabled()
                    .tvFocusSection()
                }
            }
        }
    }

    @ViewBuilder
    private func relatedShelf(_ title: String, _ items: [AnimeEntry.Related]) -> some View {
        if !items.isEmpty {
            TVShelf(title) {
                ForEach(items, id: \.anime.id) { item in
                    PosterLink(anime: item.anime, subtitle: relatedSubtitle(item))
                        .tvFocused($focus, equals: .related(item.anime.id))
                }
            }
        }
    }

    private func relatedSubtitle(_ item: AnimeEntry.Related) -> String {
        let kind: String? = switch item.relation {
        case _ where item.anime.format == "MOVIE": "Movie"
        case "PREQUEL": "Prequel"
        case "SEQUEL": "Sequel"
        case "PARENT": "Parent story"
        case "SIDE_STORY": "Side story"
        case "SPIN_OFF": "Spin-off"
        default: Format.mediaFormat(item.anime.format)
        }
        return [kind, item.anime.seasonYear.map(String.init)].compactMap { $0 }.joined(separator: "  ·  ")
    }

    private func episodeCard(_ episode: AnimeEpisode) -> some View {
        let fraction = appState.watchedFraction(mediaId: anime.id, episodeNumber: episode.episodeNumber)
        let isWatched = appState.library.isCompleted(mediaId: anime.id, episodeNumber: episode.episodeNumber)
        let minutes = appState.minutesLeft(mediaId: anime.id, episodeNumber: episode.episodeNumber)
        return Button {
            Task { await appState.play(anime: show, episode: episode, queue: episodes) }
        } label: {
            EpisodeCardLabel(
                episode: episode,
                tintHex: show.coverImage?.color,
                title: appState.episodeTitles.label(for: episode),
                subtitle: minutes.map { "\($0) min left" },
                progress: fraction,
                isWatched: isWatched
            )
            // Restart early thumbnail misses without replacing the focused button. One value shared by every
            // card made the Mac's lazy row build only the first.
            .id("\(episode.id) \(entry?.freshness?.detailsPending == true)")
        }
        .tvButtonStyle(.borderless)
        .tvFocused($focus, equals: .episode(episode.episodeNumber))
        .remoteMenuPreview(artwork: TVStyle.thumbSize, radius: TVStyle.cardRadius)
        .remotePlayPause {
            Task { await appState.play(anime: show, episode: episode, queue: episodes) }
        }
        .remoteContextMenu((appState.resumePosition(mediaId: anime.id, episodeNumber: episode.episodeNumber) <= 0 ? [] : restartActions(episode)) + [
            MenuAction(title: "Choose Source", systemImage: "server.rack") { choosingSource = episode },
        ])
    }

    private func restartActions(_ episode: AnimeEpisode) -> [MenuAction] {
        [
            MenuAction(title: "Resume", systemImage: "play.fill") {
                Task { await appState.play(anime: show, episode: episode, queue: episodes) }
            },
            MenuAction(title: "Play from Beginning", systemImage: "arrow.counterclockwise") {
                Task { await appState.play(anime: show, episode: episode, queue: episodes, fromBeginning: true) }
            },
        ]
    }
}

private struct ReleasePicker: View {
    let client: SeikaiClient
    let show: BaseAnime
    let episode: AnimeEpisode
    let movie: Bool
    let finish: (Release?, [Release]) -> Void
    @State private var choices: [Release] = []
    @State private var failure: String?
    @State private var attempt = 0
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text("Choose Source").font(.system(size: 44, weight: .bold))
            Text(movie ? show.displayTitle : "\(show.displayTitle) · Episode \(episode.episodeNumber)")
                .font(.system(size: 28)).foregroundStyle(TVStyle.textSecondary)
            if let failure {
                Text(failure)
                Button("Try Again") { attempt += 1 }.tvButtonStyle(TVPillButtonStyle())
            } else if choices.isEmpty {
                ProgressView("Finding releases…")
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(choices) { source in
                            Button { finish(source, choices) } label: {
                                SourceRowLabel(source: source, isCurrent: false).padding(.vertical, 16)
                            }
                            .tvButtonStyle(TVRowButtonStyle(multiline: true))
                            .tvFocused($focused, equals: source.id)
                        }
                    }
                    .padding(16)
                }
                .frame(maxHeight: 560)
            }
            Button("Cancel") { finish(nil, []) }.tvButtonStyle(TVPillButtonStyle())
        }
        .frame(width: 1220, alignment: .leading)
        .padding(52)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 40))
        .task(id: attempt) {
            failure = nil
            do {
                let items = try await client.releases("\(show.id):\(episode.episodeNumber)")
                guard !Task.isCancelled else { return }
                choices = items
                if items.isEmpty { failure = "No releases found." }
                focused = items.first?.id
            } catch {
                guard !Task.isCancelled else { return }
                failure = SeikaiClientError.viewerMessage(for: error, host: client.host)
            }
        }
    }
}

/// The synopsis preview is a button so "More" needs no extra focus stop; it highlights softly on focus.
private struct SynopsisButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration)
    }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        @TVControlFocus private var isFocused

        var body: some View {
            configuration.label
                .foregroundStyle(.white.opacity(isFocused ? 1 : 0.80))
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(isFocused ? 0.16 : 0))
                )
                .padding(.horizontal, -18)
                .padding(.vertical, -12)
                .animation(TVStyle.focusSpring, value: isFocused)
        }
    }
}

struct SynopsisSheet: View {
    let title: String
    let text: String

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                Text(title)
                    .font(.system(size: 44, weight: .bold))
                Text(text)
                    .font(.system(size: 29))
                    .lineSpacing(6)
                    .foregroundStyle(.white.opacity(0.86))
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .padding(.horizontal, 80)
            .padding(.vertical, 64)
            .remoteFocusable()
        }
        .frame(width: 1260, height: 760)
        .accessibilityIdentifier("synopsisSheet")
    }
}
