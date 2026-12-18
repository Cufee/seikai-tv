import AppKit
import notify
import SwiftUI

@main
struct SeikaiApp: App {
    @NSApplicationDelegateAdaptor(MacTVWindow.self) private var delegate

    /// The app's one window is `MacTVWindow`'s, made in AppKit; SwiftUI's scene only supplies menus.
    var body: some Scene {
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}

/// A borderless window that still takes the keyboard. Borderless windows can't become key by
/// default, and the remote's keys go to the key window. Titled windows get rounded corners on
/// macOS 26 even at the size of the screen, which showed the launcher's backdrop in the TV's corners.
final class TVWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Runs Seikai as a TV app on macOS: one borderless window with square corners that
/// covers the main display, with the menu bar and Dock hidden. It never uses native full screen, which
/// slides into a new Space and shows the desktop on the way.
///
/// the launcher contract (Darwin notifications, so the launcher needs no Apple Events permission):
/// - posts `<bundle id>.ready` once the window covers the screen;
/// - quits on `<bundle id>.quit`.
@MainActor
final class MacTVWindow: NSObject, NSApplicationDelegate {
    private var readyPosted = false
    private let appState = AppState()
    private var window: TVWindow?
    private var publishTask: Task<Void, Never>?
    private var signOutsSeen = 0
    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "org.example.seikai.mac" }
    private static let presentation: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar, .disableAppleMenu, .disableHideApplication]

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.registerQuit(Self.bundleID + ".quit")
        // A restored window would open at its old size and on the old Space.
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        // `seikai://` links, also the one a cold launch carries: SwiftUI's app delegate adaptor does not
        // always pass that one to `application(_:open:)`, so take the Apple Event directly.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appState = appState
        let root = RootView()
            .environment(appState)
            // The kit's controls and cards go through RemoteFocusEngine like Seikai's own.
            .environment(\.tvFocusBridge, .seikai)
            .modifier(RemoteMenuHost())
            .preferredColorScheme(.dark)
            // macOS shows scroll bars whenever a mouse is attached; a TV never does.
            .scrollIndicators(.never)
            .frame(minWidth: 1280, minHeight: 720)
            .task { await appState.handleLaunchArgumentsIfNeeded() }
        let window = TVWindow(
            contentRect: NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: root)
        window.isReleasedWhenClosed = false
        self.window = window
        NSApp.presentationOptions = Self.presentation
        NSCursor.setHiddenUntilMouseMoves(true)
        MacRemote.shared.start()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didChangeScreenNotification, NSApplication.didBecomeActiveNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.configureWindows() }
            }
        }
        // In place of SwiftUI's scene phase, which follows SwiftUI's own windows: the app in front is
        // active; hidden or behind the launcher, it is in the background.
        for (name, phase) in [(NSApplication.didBecomeActiveNotification, ScenePhase.active),
                              (NSApplication.didHideNotification, .background),
                              (NSApplication.didResignActiveNotification, .background)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appState.handleScenePhase(phase)
                }
            }
        }
        configureWindows()
        NSApp.activate()
        followContinueWatching()
    }

    /// the launcher's Top Shelf follows Continue Watching: write it whenever the list or sign-in changes.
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

    /// `seikai://` links from the launcher's Top Shelf, whether Seikai was running or not. The link is kept
    /// on `AppState` and Home opens the show once it is signed in, so one that arrives at launch waits.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where appState.open(url: url) { break }
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        appState.open(url: url)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        _ = Self.quitDeadline
        Task {
            await appState.finishForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Quitting from the launcher's Home skips the background step, so the shelf is written here too. Only
    /// the JSON: art for anything new was already saved while the list changed.
    func applicationWillTerminate(_ notification: Notification) {
        TopShelfFeed.publishCached(from: appState)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidBecomeActive(_ notification: Notification) {
        NSApp.presentationOptions = Self.presentation
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    /// Handled off the main queue, so the launcher's Home ends the app even while the main queue is
    /// stuck. Nonisolated, so the handler is not main-actor isolated: a main-actor closure run on a
    /// global queue traps at runtime.
    nonisolated private static func registerQuit(_ name: String) {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, .global()) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { MacTVWindow.leaveApp() } }
            _ = quitDeadline
        }
    }

    /// Back at the app's root: quit, so the launcher, which stays full screen underneath, shows.
    static func leaveApp() {
        NSApp.terminate(nil)
    }

    /// A stuck main queue still has an escape. Allow an in-flight save, final save,
    /// one retry, stop and shelf refresh (six seconds each) before forcing exit.
    nonisolated private static let quitDeadline: Void = DispatchQueue.global().asyncAfter(deadline: .now() + 32) { exit(0) }

    private func configureWindows() {
        // Stay on the display the launcher selected, even if it is not the main one.
        guard let window, let frame = (window.screen ?? NSScreen.main)?.frame else { return }
        NSApp.presentationOptions = Self.presentation
        window.collectionBehavior = [.fullScreenNone]
        window.hasShadow = false
        window.backgroundColor = .black
        window.isRestorable = false
        if window.frame != frame { window.setFrame(frame, display: true) }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        if window.frame == frame, !readyPosted {
            readyPosted = true
            notify_post(Self.bundleID + ".ready")
        }
    }
}
