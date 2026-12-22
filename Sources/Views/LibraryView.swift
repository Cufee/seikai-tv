import SwiftUI

/// Everything on the viewer's lists in one place: what's in progress, then one page per list status.
struct LibraryView: View {
    @Environment(AppState.self) private var appState
    @State private var selection = Section.continueWatching
    @AppStorage("pref.librarySort") private var sort = LibrarySort.recent

    private enum Section: Hashable {
        case continueWatching
        case status(String)
    }

    private var continueWatching: [AnimeEpisode] {
        appState.library.continueWatching.filter { $0.baseAnime != nil }
    }

    private var sections: [(section: Section, title: String, count: Int)] {
        var sections: [(Section, String, Int)] = []
        if !continueWatching.isEmpty {
            sections.append((.continueWatching, "Continue Watching", continueWatching.count))
        }
        for status in AppState.statusOrder {
            let count = appState.library.entries(withStatus: status).count
            if count > 0 { sections.append((.status(status), AppState.statusTitle(status), count)) }
        }
        return sections
    }

    var body: some View {
        Group {
            if sections.isEmpty {
                switch appState.libraryPhase {
                case .loading, .idle:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    TVStateMessage(
                        symbol: "wifi.exclamationmark",
                        title: "Can't Load Your Library",
                        message: message,
                        actionTitle: "Try Again",
                        action: { Task { await appState.refreshAll() } }
                    )
                case .loaded:
                    TVStateMessage(
                        symbol: "rectangle.stack",
                        title: "Your Library Is Empty",
                        message: "Shows you add to your list appear here, grouped by status.",
                        actionTitle: "Open Discover",
                        action: { appState.selectedTab = .discover }
                    )
                }
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 40) {
                        header
                        page
                    }
                    .padding(.top, 20)
                    .padding(.bottom, 80)
                }
                .scrollIndicators(.never)
                .ignoresSafeArea(edges: .horizontal)
            }
        }
        .background(Theme.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { ContinueWatchingFeedback(tab: .library) }
        .onChange(of: sections.map(\.section), initial: true) { _, available in
            if !available.contains(selection), let first = available.first { selection = first }
        }
    }

    private var header: some View {
        HStack(spacing: 28) {
            TabsPicker(title: "List", selection: $selection, options: sections.map(\.section)) { section in
                sections.first { $0.section == section }.map { "\($0.title)  \($0.count)" } ?? ""
            }

            if case .status = selection {
                ChoiceMenu(
                    title: "Sort By", systemImage: "arrow.up.arrow.down",
                    selection: $sort, options: Array(LibrarySort.allCases), label: \.title
                )
                .tvButtonStyle(TVPillButtonStyle())
                .accessibilityLabel("Sort: \(sort.title)")
            }
        }
        .padding(.horizontal, TVStyle.edge)
        .tvFocusSection()
    }

    @ViewBuilder
    private var page: some View {
        switch selection {
        case .continueWatching:
            // Four 410-pt thumbnails fill the 1760-pt safe width exactly.
            TVFocusGrid(continueWatching, columns: 4, entersAtFirst: true) { episode in
                ContinueWatchingCard(episode: episode)
            }
        case .status(let status):
            let entries = sort.sorted(appState.library.entries(withStatus: status))
            PosterGrid(items: entries.compactMap(\.media), entersAtFirst: true) { anime in
                guard let save = appState.library.continuity[String(anime.id)],
                      let minutes = appState.minutesLeft(mediaId: anime.id, episodeNumber: save.episodeNumber) else { return nil }
                return "E\(save.episodeNumber)  ·  \(minutes) min left"
            }
        }
    }
}
