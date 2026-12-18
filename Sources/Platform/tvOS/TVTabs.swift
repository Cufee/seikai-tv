import SwiftUI

/// The system tab bar.
struct AppTabs: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        TabView(selection: $state.selectedTab) {
            ForEach(AppState.AppTab.barOrder.filter { $0 != .search }, id: \.self) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab) {
                    tab.content
                }
            }
            // At the trailing end, as the HIG and the system apps place it.
            Tab(value: AppState.AppTab.search, role: .search) {
                AppState.AppTab.search.content
            }
        }
    }
}
