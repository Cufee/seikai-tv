import AppKit
import SwiftUI
import TVPlayerKit

@main
struct SeikaiApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate

    /// The app's one window is `TVAppWindow`'s; SwiftUI's scene only supplies menus.
    var body: some Scene {
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    private let appState = AppState()
    private var publishTask: Task<Void, Never>?
    private var signOutsSeen = 0

    func applicationWillFinishLaunching(_ notification: Notification) {
        // SwiftUI's delegate adaptor doesn't always pass on the `seikai://` link a cold launch carries.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appState = appState
        TVAppWindow.onPhaseChange = appState.handleScenePhase
        // Long enough for a save in progress, the final save and its retry, stopping, and the shelf.
        TVAppWindow.open(quitDeadline: 32) {
            RootView()
                .environment(appState)
                .task { await appState.handleLaunchArgumentsIfNeeded() }
        }
        followContinueWatching()
    }

    /// The launcher's Top Shelf follows Continue Watching: write it whenever the list or sign-in changes.
    private func followContinueWatching() {
        let appState = appState
        withObservationTracking {
            _ = appState.continueWatchingEpisodes.map(\.id)
            _ = appState.libraryPhase
            _ = appState.isConnected
            _ = appState.signOutCount
        } onChange: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Watch again before publishing, so a change while artwork downloads isn't missed; the
                // newest publish replaces one still running.
                self.followContinueWatching()
                if appState.signOutCount != self.signOutsSeen {
                    self.signOutsSeen = appState.signOutCount
                    TopShelfFeed.clear()
                }
                self.publishTask?.cancel()
                self.publishTask = Task { await TopShelfFeed.publish(from: appState) }
            }
        }
    }

    /// `seikai://` links from the launcher's Top Shelf. One that arrives at launch waits on `AppState`
    /// until Home is signed in.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where open(url) { break }
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        open(url)
    }

    @discardableResult
    private func open(_ url: URL) -> Bool {
        guard appState.open(url: url) else { return false }
        TVAppWindow.dismissPresentations()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await appState.finishForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Quitting skips the background step, so the shelf is written here too. Only the JSON: art for
    /// anything new was already saved while the list changed.
    func applicationWillTerminate(_ notification: Notification) {
        TopShelfFeed.publishCached(from: appState)
    }
}
