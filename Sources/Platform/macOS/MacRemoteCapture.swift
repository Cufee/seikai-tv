import SwiftUI
import TVPlayerKit

/// Records every press for Settings › Remote Input Tester. Back is recorded and then handled normally, so
/// the tester can always be left.
struct RemoteCaptureView: View {
    let onEvent: (RecordedRemoteEvent) -> Void
    @State private var id = UUID()

    var body: some View {
        Color.clear
            .onAppear {
                let onEvent = onEvent
                var pressed: [TVRemoteButton: Date] = [:]
                TVFocusEngine.shared.addInterceptor(id, layer: .max) { button, phase in
                    var detail: String?
                    switch phase {
                    case .down:
                        pressed[button] = Date()
                        detail = "Pressed"
                    case .repeated:
                        break
                    case .up:
                        let held = pressed.removeValue(forKey: button).map { Int(-$0.timeIntervalSinceNow * 1000) } ?? 0
                        detail = held >= 500 ? "Held \(held) ms" : "Released after \(held) ms"
                    }
                    if let detail {
                        onEvent(RecordedRemoteEvent(timestamp: Date(), channel: "Button", name: button.title, detail: detail))
                    }
                    return button != .back
                }
            }
            .onDisappear { TVFocusEngine.shared.removeInterceptor(id) }
    }
}

private extension TVRemoteButton {
    var title: String {
        switch self {
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .select: "Select"
        case .back: "Back"
        case .playPause: "Play/Pause"
        case .longSelect: "Select (held)"
        }
    }
}
