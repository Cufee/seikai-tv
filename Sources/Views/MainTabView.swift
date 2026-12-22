import SwiftUI

/// The app's tabs, in tab-bar order. Each platform draws its own bar (`AppTabs` in `Platform/`) from this.
extension AppState.AppTab {
    /// In the order the three apps share (TVNavRole): Home, what to browse, the viewer's own, Settings,
    /// Search last.
    static var barOrder: [AppState.AppTab] {
        [.home, .discover, .schedule, .library, .settings, .search].tvNavOrdered(by: \.navRole)
    }

    var navRole: TVNavRole {
        switch self {
        case .home: .home
        case .discover, .schedule: .browse
        case .library: .personal
        case .settings: .settings
        case .search: .search
        }
    }

    var title: String {
        switch self {
        case .search: "Search"
        case .home: "Home"
        case .library: "Library"
        case .discover: "Discover"
        case .schedule: "Schedule"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .search: "magnifyingglass"
        case .home: "house"
        case .library: "rectangle.stack"
        case .discover: "sparkles"
        case .schedule: "calendar"
        case .settings: "gearshape"
        }
    }

    @MainActor @ViewBuilder
    var content: some View {
        switch self {
        case .search: ShowStack(tab: self) { SearchView() }
        case .home: ShowStack(tab: self) { HomeView() }
        case .library: ShowStack(tab: self) { LibraryView() }
        case .discover: ShowStack(tab: self) { DiscoverView() }
        case .schedule: ShowStack(tab: self) { ScheduleView() }
        case .settings: NavigationStack { SettingsView() }
        }
    }
}

struct MainTabView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        AppTabs()
            .modifier(ScheduleTabs())
            .id(ObjectIdentifier(appState.client))
    }
}

/// Opens a show's page on top of whatever the tab is showing.
struct OpenShowAction {
    /// How many show pages are open in this tab.
    var openPages = 0
    var open: (BaseAnime) -> Void = { _ in }

    func callAsFunction(_ anime: BaseAnime) { open(anime) }
}

extension EnvironmentValues {
    @Entry var openShow = OpenShowAction()
    @Entry var openCollection: (DiscoverCollection) -> Void = { _ in }
}

/// A tab's navigation stack. Its show pages are the entries of one list, in the order they were
/// opened, and everything that opens a show adds to that list: a poster (a `NavigationLink` with the
/// show as its value) or `openShow` from the environment.
///
/// Do not open a show with `navigationDestination(item:)` or `(isPresented:)`. SwiftUI keeps such a
/// page in front of every page pushed after it: selecting a prequel on a season's page that had been
/// opened that way put the prequel underneath and showed the season again, and Back then revealed
/// the prequel.
struct ShowStack<Root: View>: View {
    @Environment(AppState.self) private var appState
    let tab: AppState.AppTab
    @ViewBuilder var root: () -> Root
    @State private var pages = NavigationPath()

    var body: some View {
        NavigationStack(path: $pages) {
            root()
                .navigationDestination(for: BaseAnime.self) { anime in
                    AnimeDetailView(anime: anime)
                }
                .navigationDestination(for: DiscoverCollection.self) { collection in
                    CollectionView(collection: collection)
                }
        }
        #if os(tvOS)
        // A Back during the first push interrupts tvOS's focus handoff and loses the original poster.
        .transaction(value: pages.count) { $0.disablesAnimations = true }
        #endif
        // Around the stack, not its first page, so the posters on a show's page can open the card too.
        .quickDetailHost()
        .onChange(of: pages.isEmpty) { _, empty in appState.showDetails(!empty, in: tab) }
        .environment(\.openShow, OpenShowAction(openPages: pages.count) { pages.append($0) })
        .environment(\.openCollection) { pages.append($0) }
        .remotePopHandler(isEnabled: !pages.isEmpty) { [depth = pages.count] in
            if depth > 0, pages.count == depth { pages.removeLast() }
        }
    }
}
