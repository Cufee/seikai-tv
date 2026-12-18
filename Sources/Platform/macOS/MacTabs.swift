import SwiftUI

/// The tab bar across the top of the screen, as tvOS draws it. Focusing a tab shows it; Down enters
/// the page. Back inside a page returns to the bar, and Back on the bar leaves the app.
/// A tab's page stays alive once opened, so its place is kept when the viewer comes back to it.
struct AppTabs: View {
    @Environment(AppState.self) private var appState
    @State private var opened: Set<AppState.AppTab> = []
    @State private var bar = FocusSection()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(AppState.AppTab.barOrder, id: \.self) { tab in
                    Button { appState.selectedTab = tab } label: {
                        if tab == .search {
                            Image(systemName: tab.systemImage)
                        } else {
                            Text(tab.title)
                        }
                    }
                    .tvButtonStyle(TabButtonStyle(tab: tab))
                    .remoteSectionEntry(tab == appState.selectedTab)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .environment(\.remoteSection, bar)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bar.frame = $0 }
            .padding(.top, 46)
            .padding(.bottom, 10)
            .zIndex(1)

            ZStack {
                ForEach(AppState.AppTab.barOrder.filter(opened.contains), id: \.self) { tab in
                    let showing = tab == appState.selectedTab
                    tab.content
                        .opacity(showing ? 1 : 0)
                        .allowsHitTesting(showing)
                        .environment(\.remoteActive, showing)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(BackHandlerModifier(kind: .tabBar) {
            if RemoteFocusEngine.shared.focus(section: bar) { return true }
            MacTVWindow.leaveApp()
            return true
        })
        .onChange(of: appState.selectedTab, initial: true) { _, tab in opened.insert(tab) }
    }
}

private struct TabButtonStyle: ButtonStyle {
    let tab: AppState.AppTab
    func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration, tab: tab) }

    struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let tab: AppState.AppTab
        @Environment(AppState.self) private var appState
        @TVControlFocus private var isFocused

        var body: some View {
            let selected = appState.selectedTab == tab
            configuration.label
                // tvOS 27's tab bar: Medium labels in a 68 pt glass capsule; the selected tab a lighter
                // capsule, the focused one white.
                .font(.system(size: 29, weight: .medium))
                .foregroundStyle(isFocused ? Color.black : (selected ? Color.white : TVStyle.textSecondary))
                .padding(.horizontal, 26)
                .frame(height: 52)
                .background(Capsule().fill(isFocused ? Color.white : (selected ? Color.white.opacity(0.18) : .clear)))
                .scaleEffect(isFocused ? 1.04 : 1)
                .animation(TVStyle.focusSpring, value: isFocused)
                // As on tvOS, moving along the bar switches the page underneath.
                .onChange(of: isFocused) { _, focused in
                    // Not while a `seikai://` link waits for Home: the engine's first focus at launch
                    // lands on the bar's first tab and would take the page away from the link.
                    if focused, !selected, appState.debugDetailMediaId == nil, RemoteFocusEngine.shared.hasUserInput {
                        appState.selectedTab = tab
                    }
                }
        }
    }
}
