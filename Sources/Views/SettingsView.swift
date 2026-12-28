import CoreImage.CIFilterBuiltins
import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var cacheCleared = false
    @State private var confirmSignOut = false
    @State private var showRemoteTester = false

    var body: some View {
        @Bindable var state = appState

        // The scroll view is the screen's root so the tab bar slides away as the list scrolls; the
        // summary stays put beside it.
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 44) {
                SettingsSection("Playback") {
                    SettingsChoice(
                        "Autoplay",
                        selection: Binding<Int?>(
                            get: { appState.autoPlayNextEnabled ? appState.stillWatchingLimit : nil },
                            set: { limit in
                                if let limit { appState.stillWatchingLimit = limit }
                                appState.autoPlayNextEnabled = limit != nil
                            }
                        ),
                        options: [(nil, "Off"), (2, "Ask after 2 episodes"), (3, "Ask after 3 episodes"),
                                  (5, "Ask after 5 episodes"), (0, "Always")]
                    )
                    SettingsChoice(
                        "Openings and Endings",
                        selection: $state.skipMode,
                        options: [(.button, "Show Skip Button"), (.auto, "Skip Automatically"), (.off, "Don’t Skip")]
                    )
                    SettingsChoice(
                        "Playback Speed",
                        selection: Binding(get: { appState.playbackRate }, set: { appState.setPlaybackRate($0) }),
                        options: [0.75, 1.0, 1.25, 1.5, 2.0].map { ($0, $0 == 1 ? "Normal" : TVFormat.rate($0)) }
                    )
                    SettingsToggle("Level Volume", detail: "Plays every video at a similar volume, without changing its dynamics.",
                                   isOn: $state.levelsVolume)
                }

                SettingsSection("Remote") {
                    SettingsToggle("Play/Pause Starts the Focused Show", isOn: $state.playPauseStartsPlayback)
                    SettingsToggle("Channel Buttons Change Episode", isOn: $state.channelChangesEpisode)
                    SettingsToggle("Colour Buttons Open Audio & Subtitles", isOn: $state.colorKeysEnabled)
                    SettingsLink("Remote Input Tester") { showRemoteTester = true }
                }

                SettingsSection("Advanced") {
                    SettingsToggle("Show Playback Statistics", isOn: $state.showPlaybackStatsOverlay)
                    Button {
                        Task {
                            await ImagePipeline.shared.clearAll()
                            cacheCleared = true
                        }
                    } label: {
                        SettingsRowLabel(title: "Clear Image Cache", value: cacheCleared ? "Cleared" : nil)
                    }
                    .tvButtonStyle(TVRowButtonStyle())
                }

                SettingsSection("Server") {
                    Button {
                        confirmSignOut = true
                    } label: {
                        SettingsRowLabel(title: "Sign Out", value: appState.serverHost)
                    }
                    .tvButtonStyle(TVRowButtonStyle())
                }

                SettingsSection("Credits") {
                    CreditLink(title: "Episode images: TVmaze", url: URL(string: "https://www.tvmaze.com/")!)
                    CreditLink(title: "CC BY-SA 4.0", url: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!)
                    CreditLink(title: "Skip times from AniSkip", url: URL(string: "https://aniskip.com/")!)
                    CreditLink(title: "ODbL 1.0", url: URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!)
                }
            }
            .padding(.leading, TVStyle.edge + 660)
            .padding(.trailing, TVStyle.edge)
            .padding(.top, 40)
            .padding(.bottom, 80)
        }
        .scrollIndicators(.never)
        .overlay(alignment: .topLeading) {
            summaryPane
                .padding(.leading, TVStyle.edge)
                .padding(.top, 60)
        }
        .background(Theme.canvas.ignoresSafeArea())
        .remotePage(isPresented: $showRemoteTester) { RemoteInputTesterView() }
        .remotePopHandler(isEnabled: showRemoteTester) { showRemoteTester = false }
        .remoteConfirm(
            "Sign out of \(appState.serverHost)?",
            isPresented: $confirmSignOut,
            message: "You'll need to pair this device again to watch. Your library and progress stay on the server.",
            action: MenuAction(title: "Sign Out", isDestructive: true) { appState.signOut() }
        )
    }

    // MARK: Summary pane

    private var summaryPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            Wordmark(size: 56)
            Text("Version \(appVersion)")
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(TVStyle.textTertiary)
                .padding(.top, 4)
                .padding(.bottom, 40)

            VStack(alignment: .leading, spacing: 18) {
                fact("Server", appState.serverHost)
                if let name = appState.accountName, !name.isEmpty {
                    fact("Account", name)
                }
                fact("Player", appState.engine.engineName)
                fact("Match Content", DisplayMatching.settingsStatus)
                if let expiry = appState.buildProfile.expirationDate {
                    fact("Build Expires", expiry.formatted(date: .abbreviated, time: .shortened))
                }
            }
            .padding(28)
            .frame(width: 560, alignment: .leading)
            .background(TVStyle.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(label)
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(TVStyle.textTertiary)
                .frame(width: 170, alignment: .leading)
            Text(value)
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                // Wraps rather than shrinking below a readable size (a long player name).
                .lineLimit(2)
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}

// MARK: - Settings building blocks

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // tvOS 27 section headers: small, gray, no longer all caps.
            Text(title)
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(TVStyle.textTertiary)
                .padding(.leading, 28)
                .padding(.bottom, 4)
            content()
        }
        .tvFocusSection()
    }
}

struct SettingsRowLabel: View {
    let title: String
    var detail: String? = nil
    var value: String? = nil
    var showsChevron = false
    @Environment(\.tvRowIsFocused) private var isFocused

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 29, weight: .medium))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 23))
                        .foregroundStyle(isFocused ? Color.black.opacity(0.6) : TVStyle.textSecondary)
                }
            }
            .padding(.vertical, detail == nil ? 0 : 14)
            Spacer(minLength: 20)
            if let value {
                Text(value)
                    .font(.system(size: 27))
                    .foregroundStyle(isFocused ? Color.black.opacity(0.6) : TVStyle.textSecondary)
                    .lineLimit(1)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.black.opacity(0.5) : TVStyle.textTertiary)
            }
        }
    }
}

/// On/off row. Select flips it, the tvOS Settings convention.
struct SettingsToggle: View {
    let title: String
    let detail: String?
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            SettingsRowLabel(title: title, detail: detail, value: isOn ? "On" : "Off")
        }
        .tvButtonStyle(TVRowButtonStyle(multiline: detail != nil))
    }
}

/// Row with a short list of values. Select steps to the next value, like tvOS Settings.
struct SettingsChoice<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]

    init(_ title: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.title = title
        self._selection = selection
        self.options = options.map { (value: $0.0, label: $0.1) }
    }

    var body: some View {
        Button {
            let index = options.firstIndex { $0.value == selection } ?? -1
            selection = options[(index + 1) % options.count].value
        } label: {
            SettingsRowLabel(title: title, value: options.first { $0.value == selection }?.label ?? "")
        }
        .tvButtonStyle(TVRowButtonStyle())
    }
}

struct SettingsLink: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            SettingsRowLabel(title: title, showsChevron: true)
        }
        .tvButtonStyle(TVRowButtonStyle())
    }
}

private struct CreditLink: View {
    let title: String
    let url: URL

    @State private var showCode = false

    var body: some View {
        SettingsLink(title) { showCode = true }
            .remoteSheet(isPresented: $showCode) {
                VStack(spacing: 28) {
                    Text(title).font(.tv(.title2, weight: .bold))
                    if let code = qrCode {
                        Image(decorative: code, scale: 1)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 300, height: 300)
                            .padding(44)
                            .background(.white, in: RoundedRectangle(cornerRadius: 24))
                    }
                    Text(verbatim: url.absoluteString).font(.tv(.body))
                    Button("Done") { showCode = false }
                        .tvButtonStyle(TVPillButtonStyle())
                }
                .padding(60)
            }
    }

    private var qrCode: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}

// MARK: - Remote Input Tester

/// Shows exactly what tvOS delivers for each button on any remote (Siri Remote, a TV remote over
/// HDMI-CEC, a learned IR remote, the iPhone remote, a keyboard).
struct RemoteInputTesterView: View {
    @State private var events: [RecordedRemoteEvent] = []

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()

            RemoteCaptureView { record($0) }
                .ignoresSafeArea()

            HStack(alignment: .top, spacing: 60) {
                VStack(alignment: .leading, spacing: 0) {
                    Image(systemName: "appletvremote.gen4")
                        .font(.system(size: 76, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.bottom, 30)
                    Text("Remote Input Tester")
                        .font(.system(size: 48, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.bottom, 14)
                    Text("Press any button on any remote. Each press appears on the right with how \(PlatformCopy.systemName) reported it.")
                        .font(.system(size: 27))
                        .lineSpacing(4)
                        .foregroundStyle(TVStyle.textSecondary)
                        .padding(.bottom, 30)

                    VStack(alignment: .leading, spacing: 14) {
                        hint("appletvremote.gen4", "Arrows, Select, Play/Pause, Back")
                        hint("tv", "TV remote: Channel, 123, colour keys")
                        hint("playpause", "Play, Pause, Stop, Fast-Forward, Next")
                    }

                    Spacer()

                    Text("Press Back to leave")
                        .font(.system(size: 25, weight: .medium))
                        .foregroundStyle(TVStyle.textTertiary)
                }
                .frame(width: 600, alignment: .leading)

                VStack(alignment: .leading, spacing: 10) {
                    if events.isEmpty {
                        VStack(spacing: 14) {
                            ProgressView()
                            Text("Waiting for a button press…")
                                .font(.system(size: 27))
                                .foregroundStyle(TVStyle.textSecondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ForEach(Array(events.prefix(11).enumerated()), id: \.element.id) { index, event in
                            HStack(spacing: 20) {
                                Text(event.name)
                                    .font(.system(size: 29, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 300, alignment: .leading)
                                    .lineLimit(1)
                                Text(event.detail)
                                    .font(.system(size: 25).monospacedDigit())
                                    .foregroundStyle(TVStyle.textSecondary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                Text(event.channel)
                                    .font(.system(size: 23, weight: .semibold))
                                    .foregroundStyle(TVStyle.textSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Theme.surfaceStrong, in: Capsule())
                            }
                            .padding(.horizontal, 24)
                            .frame(height: 68)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(index == 0 ? Theme.surfaceStrong : TVStyle.surface)
                            )
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 70)
            .allowsHitTesting(false)
        }
        .hidesTabBar()
        .onAppear {
            // Media keys (Play, Stop, Next…) are only delivered to the app that is "now playing".
            NowPlayingCoordinator.shared.activate { _, event in
                record(event)
            }
            NowPlayingCoordinator.shared.updateNowPlaying(
                animeTitle: "Seikai",
                episodeTitle: "Remote Input Tester",
                currentTime: 0,
                duration: 60,
                isPlaying: true
            )
        }
        .onDisappear {
            NowPlayingCoordinator.shared.deactivate()
        }
    }

    private func record(_ event: RecordedRemoteEvent) {
        events.insert(event, at: 0)
        if events.count > 40 {
            events.removeLast(events.count - 40)
        }
    }

    private func hint(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .frame(width: 36)
            Text(text)
                .font(.system(size: 25))
        }
        .foregroundStyle(TVStyle.textTertiary)
    }
}
