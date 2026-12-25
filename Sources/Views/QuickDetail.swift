import SwiftUI

/// What a poster can open from anywhere in a tab: the show's page, or its whole description.
struct QuickDetailAction {
    var push: (BaseAnime) -> Void = { _ in }
    var describe: (BaseAnime) -> Void = { _ in }

    func details(_ anime: BaseAnime) { push(anime) }
    /// The show's whole description, over the page.
    func about(_ anime: BaseAnime) { describe(anime) }
}

extension EnvironmentValues {
    @Entry var showQuickDetail = QuickDetailAction()
}

extension View {
    /// Lets every poster inside this tab open its show. `ShowStack` applies it to the tab's navigation stack.
    func quickDetailHost() -> some View { modifier(QuickDetailHost()) }
}

private struct QuickDetailHost: ViewModifier {
    @Environment(\.openShow) private var openShow
    @State private var described: BaseAnime?

    func body(content: Content) -> some View {
        content
            .environment(\.showQuickDetail, QuickDetailAction(push: { openShow($0) }, describe: { described = $0 }))
            .remoteSheet(isPresented: Binding(get: { described != nil }, set: { if !$0 { described = nil } })) {
                if let anime = described {
                    SynopsisSheet(title: anime.displayTitle, text: anime.description ?? "")
                }
            }
    }
}

extension AppState {
    /// The recent save identifies a resumable episode, not a count of episodes watched.
    func playTitle(for anime: BaseAnime) -> String {
        if let saved = library.continuity[String(anime.id)],
           minutesLeft(mediaId: anime.id, episodeNumber: saved.episodeNumber) != nil {
            return "Resume E\(saved.episodeNumber)"
        }
        return "Play"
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
