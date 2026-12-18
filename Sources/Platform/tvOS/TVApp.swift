import SwiftUI

@main
struct SeikaiApp: App {
    @State private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .preferredColorScheme(.dark)
                .task {
                    await appState.handleLaunchArgumentsIfNeeded()
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    appState.handleScenePhase(phase)
                }
        }
    }
}
