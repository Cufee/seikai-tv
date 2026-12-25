import SwiftUI
import TVPlayerKit

struct AppTabs: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState
        TVTabView(selection: $state.selectedTab, tabs: AppState.AppTab.barOrder.map {
            TVTab($0.title, systemImage: $0.systemImage, id: $0, isSearch: $0 == .search)
        }) { $0.content }
    }
}

/// Opens a show's page on top of whatever the tab is showing.
struct ShowStack<Root: View>: View {
    @Environment(AppState.self) private var appState
    let tab: AppState.AppTab
    @ViewBuilder var root: () -> Root
    @State private var pages: [Page] = []

    private enum Page: Hashable {
        case show(BaseAnime)
        case collection(DiscoverCollection)
    }

    var body: some View {
        TVNavigationStack(path: $pages, root: root) { page in
            switch page {
            case .show(let anime): AnimeDetailView(anime: anime)
            case .collection(let collection): CollectionView(collection: collection)
            }
        }
        .quickDetailHost()
        .onChange(of: pages.isEmpty) { _, empty in appState.showDetails(!empty, in: tab) }
        .environment(\.openShow, OpenShowAction(
            openPages: pages.count, open: { pages.append(.show($0)) }, collection: { pages.append(.collection($0)) }
        ))
    }
}
