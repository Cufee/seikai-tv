import AppKit
import SwiftUI

/// The engine's video surface under the shared player's overlay. Like tvOS's `PlayerHostViewController`,
/// the host sees every remote command first: with nothing focusable on screen it turns arrows into skips,
/// Up into the HUD and Down into the episode list, and Back and Play/Pause always go to the player. When
/// the HUD or a panel is up, arrows and Select drive the overlay's controls through `RemoteFocusEngine`.
struct MacPlayerHost: View {
    let config: PlayerHostConfiguration

    @Environment(\.remoteLayer) private var layer
    @State private var id = UUID()

    /// Hands `PlayerScreen` this host.
    static let provider = PlayerHostProvider(id: "seikai.mac") { AnyView(MacPlayerHost(config: $0)) }

    var body: some View {
        ZStack {
            PlayerSurface(engine: config.engine)
            config.overlay
        }
        .onAppear { install() }
        .onChange(of: config.focusDomain) { _, _ in install() }
        .onDisappear { RemoteFocusEngine.shared.removeInterceptor(id) }
    }

    private func install() {
        let domain = config.focusDomain
        let owns = config.hostOwnsDirectionalPresses
        let onCommand = config.onCommand
        let onActivity = config.onActivity
        RemoteFocusEngine.shared.pushInterceptor(id, layer: layer) { command in
            onActivity()
            switch command {
            case .back:
                onCommand(.menu)
                return true
            case .playPause:
                onCommand(.playPause)
                return true
            default:
                break
            }
            guard domain == .host, owns() else { return false }
            switch command {
            case .left: onCommand(.skipBackward(seconds: 10))
            case .right: onCommand(.skipForward(seconds: 10))
            case .up: onCommand(.showHUD)
            case .down: onCommand(.openEpisodes)
            case .select, .contextMenu: onCommand(.select)
            default: return false
            }
            return true
        }
    }
}

/// Connects the kit's controls (`tvButtonStyle`, `tvFocusSection`, `tvMoveCommand`, `tvFocused`), the
/// player's and Seikai's own, to `RemoteFocusEngine`.
extension TVFocusBridge {
    static let seikai = TVFocusBridge(
        id: "seikai.mac",
        control: { content, trigger in
            AnyView(RemoteControl(kind: .button(trigger)) { content })
        },
        section: { content in AnyView(content.remoteFocusSection()) },
        move: { content, action in AnyView(content.remoteMoveCommand(action)) },
        focusObserver: { content, onChange in
            AnyView(content.transformEnvironment(\.remoteControlActions) { $0.focusObservers.append(onChange) })
        }
    )
}

// MARK: - Remote Input Tester capture

/// Records every remote command for Settings › Remote Input Tester. Back is recorded and then handled
/// normally, so the tester can always be left.
struct RemoteCaptureView: View {
    let onEvent: (RecordedRemoteEvent) -> Void
    @State private var id = UUID()

    var body: some View {
        Color.clear
            .onAppear {
                let onEvent = onEvent
                RemoteFocusEngine.shared.onCommand = { command in
                    onEvent(RecordedRemoteEvent(timestamp: Date(), channel: "Remote", name: command.title, detail: "Pressed"))
                }
                RemoteFocusEngine.shared.pushInterceptor(id, layer: .max) { $0 != .back }
            }
            .onDisappear {
                RemoteFocusEngine.shared.onCommand = nil
                RemoteFocusEngine.shared.removeInterceptor(id)
            }
    }
}

private extension MacRemoteCommand {
    var title: String {
        switch self {
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .select: "Select"
        case .back: "Back"
        case .playPause: "Play/Pause"
        case .contextMenu: "Select (held)"
        }
    }
}
