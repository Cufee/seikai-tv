import SwiftUI

/// Opens the quick-detail card for a show (posters call it on a long press of Select), or goes straight
/// to the show's page.
struct QuickDetailAction {
    var open: (BaseAnime) -> Void = { _ in }
    var push: (BaseAnime) -> Void = { _ in }
    var describe: (BaseAnime) -> Void = { _ in }

    func callAsFunction(_ anime: BaseAnime) { open(anime) }
    func details(_ anime: BaseAnime) { push(anime) }
    /// The show's whole description, over the page.
    func about(_ anime: BaseAnime) { describe(anime) }
}

extension EnvironmentValues {
    @Entry var showQuickDetail = QuickDetailAction()
}

extension View {
    /// Lets every poster inside this tab open the quick-detail card. `ShowStack` applies it to the
    /// tab's navigation stack; "Details" opens the show's page on that stack.
    func quickDetailHost() -> some View { modifier(QuickDetailHost()) }
}

private struct QuickDetailHost: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(\.openShow) private var openShow
    @State private var presented: BaseAnime?
    @State private var followUp: QuickDetailCard.Action?
    @State private var described: BaseAnime?

    func body(content: Content) -> some View {
        content
            .environment(\.showQuickDetail, QuickDetailAction(
                open: { presented = $0 }, push: { openShow($0) }, describe: { described = $0 }
            ))
            .remoteSheet(isPresented: Binding(get: { described != nil }, set: { if !$0 { described = nil } })) {
                if let anime = described {
                    SynopsisSheet(title: anime.displayTitle, text: anime.description ?? "")
                }
            }
            .remoteCover(item: $presented, onDismiss: runFollowUp) { anime in
                QuickDetailCard(anime: anime) { action in
                    followUp = action
                    presented = nil
                }
                .environment(appState)
                .presentationBackground(.clear)
            }
    }

    /// The player and the show's page are presented by other parts of the app, so they start only once
    /// the card has closed and focus is back on the poster it came from. Leaving the page before
    /// that loses the viewer's place: Back would land on the first poster of the page instead.
    private func runFollowUp() {
        guard let action = followUp else { return }
        followUp = nil
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            switch action {
            case .play(let anime, let queue): await appState.play(anime: anime, queue: queue)
            case .details(let anime): openShow(anime)
            }
        }
    }
}

/// A glass card over the page with what a viewer needs to decide: what the show is, where they are in
/// it, and the three things they can do about it. Back closes it and focus returns to the poster.
struct QuickDetailCard: View {
    enum Action {
        case play(BaseAnime, [AnimeEpisode]?)
        case details(BaseAnime)
    }

    @Environment(AppState.self) private var appState
    let anime: BaseAnime
    let perform: (Action) -> Void

    @State private var detail: BaseAnime?
    @State private var freshness: CatalogFreshness?
    @State private var queue: [AnimeEpisode]?
    @State private var isShown = false
    @FocusState private var focus: Target?

    private enum Target: Hashable { case play, list, details }

    private var isReleased: Bool {
        if let queue { return !queue.isEmpty }
        return anime.status == "FINISHED" || anime.status == "RELEASING"
    }

    /// The recent save identifies a resumable episode, not a count of episodes watched.
    static func playTitle(for anime: BaseAnime, in appState: AppState) -> String {
        if let saved = appState.library.continuity[String(anime.id)],
           appState.minutesLeft(mediaId: anime.id, episodeNumber: saved.episodeNumber) != nil {
            return "Resume E\(saved.episodeNumber)"
        }
        return "Play"
    }

    var body: some View {
        ZStack {
            Color.black.opacity(isShown ? 0.55 : 0)
                .ignoresSafeArea()

            HStack(alignment: .top, spacing: 48) {
                Artwork(
                    url: anime.coverImage?.best,
                    maxPixelSize: ArtworkSize.poster,
                    tintHex: anime.coverImage?.color,
                    placeholderSymbol: "film"
                )
                .frame(width: 328, height: 492)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

                VStack(alignment: .leading, spacing: 0) {
                    Text(anime.displayTitle)
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .padding(.bottom, 10)

                    if let freshness, freshness.stale {
                        Text(freshness.catalogNote).font(.caption).foregroundStyle(TVStyle.textSecondary)
                    }
                    MetadataLine(parts: Format.metadata(for: detail ?? anime), font: .system(size: 25, weight: .medium))
                        .padding(.bottom, 6)

                    if let genres = anime.genres?.prefix(4), !genres.isEmpty {
                        MetadataLine(parts: [genres.joined(separator: ", ")], color: TVStyle.textTertiary)
                            .padding(.bottom, 18)
                    }

                    if let synopsis = detail?.description ?? anime.description, !synopsis.isEmpty {
                        Text(synopsis)
                            .font(.system(size: 25))
                            .lineSpacing(4)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(5)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 16)

                    HStack(spacing: 20) {
                        if isReleased {
                            Button {
                                perform(.play(detail ?? anime, queue))
                            } label: {
                                Label(Self.playTitle(for: anime, in: appState), systemImage: "play.fill")
                            }
                            .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                            .tvFocused($focus, equals: .play)
                        }

                        ListStatusMenu(mediaID: anime.id)
                            .tvFocused($focus, equals: .list)

                        Button {
                            perform(.details(detail ?? anime))
                        } label: {
                            Label("Details", systemImage: "info.circle")
                        }
                        .tvButtonStyle(TVPillButtonStyle())
                        .tvFocused($focus, equals: .details)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(46)
            .frame(width: 1180, height: 584)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 44, style: .continuous))
            .scaleEffect(isShown ? 1 : 0.94)
            .opacity(isShown ? 1 : 0)
            .tvFocusSection()
        }
        #if os(tvOS)
        .defaultFocus($focus, isReleased ? .play : .list)
        #else
        // The Mac's engine moves focus itself; a `defaultFocus` there pulls each move back to Play.
        .task { if focus == nil { focus = isReleased ? .play : .list } }
        #endif
        .remotePlayPause {
            if isReleased { perform(.play(detail ?? anime, queue)) }
        }
        .task(id: anime.id) {
            // Browse cards don't include a synopsis. Fetch only the card the viewer opened.
            let (entry, episodes) = await appState.loadAnimeEntry(mediaId: anime.id)
            guard !Task.isCancelled, let entry else { return }
            detail = entry.media
            freshness = entry.freshness
            if episodes.isEmpty, focus == .play { focus = .list }
            queue = episodes
        }
        .onAppear {
            withAnimation(.spring(duration: 0.28)) { isShown = true }
        }
        .accessibilityIdentifier("quickDetail")
    }
}

struct ListStatusMenu: View {
    @Environment(AppState.self) private var appState
    let mediaID: Int

    private func actions(current: String?) -> [MenuAction] {
        var actions = AppState.statusOrder.map { status in
            MenuAction(title: AppState.statusTitle(status), isChecked: current == status) { setStatus(status) }
        }
        if current != nil {
            actions.append(MenuAction(title: "Remove from List", systemImage: "trash", isDestructive: true) { setStatus(nil) })
        }
        return actions
    }

    var body: some View {
        let listStatus = appState.listStatus(for: mediaID)
        ActionMenu(actions: actions(current: listStatus)) {
            if let listStatus {
                Label(AppState.statusTitle(listStatus), systemImage: "checkmark")
            } else {
                Label("Add to List", systemImage: "plus")
            }
        }
        .tvButtonStyle(TVPillButtonStyle())
    }

    private func setStatus(_ status: String?) {
        appState.setListStatus(mediaId: mediaID, status: status)
    }
}
