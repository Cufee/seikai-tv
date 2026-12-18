import Foundation
import IOKit.pwr_mgt

/// Mac side of `NowPlayingCoordinator`. macOS has no audio session to claim; media keys reach
/// `MPRemoteCommandCenter` on their own. While a video plays the display must not sleep.
@MainActor
enum PlatformMediaSession {
    private static var displaySleepAssertion: IOPMAssertionID = 0
    static let mpvExclusiveAudio = false

    static func claimPlaybackAudio() {}
    static func releasePlaybackAudio() {}

    static func setPlaybackActive(_ active: Bool) {}

    static func setKeepAwake(_ active: Bool) {
        if active, displaySleepAssertion == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Seikai is playing a video" as CFString,
                &displaySleepAssertion
            )
        } else if !active, displaySleepAssertion != 0 {
            IOPMAssertionRelease(displaySleepAssertion)
            displaySleepAssertion = 0
        }
    }

    /// Nothing interrupts a Mac's audio output the way a call or Siri does on tvOS.
    static func observeInterruptions(_ handler: @escaping @MainActor (String, RemoteCommand?) -> Void) {}
}
