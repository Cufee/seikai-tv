/// Leave frame pacing to macOS to avoid blanking the screen between episodes.
@MainActor
enum DisplayMatching {
    static var isEnabled: Bool { false }
    static var settingsStatus: String { "Off on Mac" }
}
