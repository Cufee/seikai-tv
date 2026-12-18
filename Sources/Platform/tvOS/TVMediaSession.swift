import AVFoundation
import UIKit

/// tvOS side of `NowPlayingCoordinator`: the audio session, the idle timer and remote-control events.
@MainActor
enum PlatformMediaSession {
    static let mpvExclusiveAudio = true

    /// Exclusive long-form playback (no `.mixWithOthers`), so Bluetooth/AirPods buttons, CEC transport
    /// keys, Control Center, and iPhone Remote route to Seikai instead of background music.
    static func claimPlaybackAudio() {
        // A release still queued must not undo this claim.
        releaseTask?.cancel()
        claimGeneration += 1
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormAudio, options: [])
            try session.setActive(true)
            if !claimed { playbackLog.info("audio session claimed") }
            claimed = true
        } catch {
            playbackLog.info("audio session claim refused: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static var claimed = false
    private static var claimGeneration = 0
    private static var releaseTask: Task<Void, Never>?

    /// Gives the long-form audio route back, telling other apps they may resume. Left claimed, it stayed
    /// Seikai's while other apps played, and once AirPods connected and dropped, playback in every app
    /// stalled until the Apple TV restarted. mpv stops its audio unit asynchronously, so a release
    /// refused while it is still running is tried again shortly, unless playback claims the route first.
    static func releasePlaybackAudio() {
        guard claimed else { return }
        releaseTask?.cancel()
        let generation = claimGeneration
        releaseTask = Task { @MainActor in
            for attempt in 1...4 {
                // Checked right before each attempt: a claim made since then wins.
                guard !Task.isCancelled, generation == claimGeneration else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    claimed = false
                    playbackLog.info("audio session released")
                    return
                } catch {
                    playbackLog.info("audio session release \(attempt) refused: \(error.localizedDescription, privacy: .public)")
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// The Apple TV and the TV it drives don't go to sleep while this is on.
    static func setKeepAwake(_ awake: Bool) {
        guard UIApplication.shared.isIdleTimerDisabled != awake else { return }
        UIApplication.shared.isIdleTimerDisabled = awake
        playbackLog.info("keep awake \(awake ? "on" : "off", privacy: .public)")
    }

    static func setPlaybackActive(_ active: Bool) {
        if active {
            UIApplication.shared.beginReceivingRemoteControlEvents()
        } else {
            UIApplication.shared.endReceivingRemoteControlEvents()
        }
    }

    /// Reports audio interruptions and lost routes as player commands: pause when one begins or when
    /// headphones disconnect (instead of blasting the TV speakers), play when the system says to resume.
    /// `interruption.ended` is reported even without a command so the session can be reclaimed.
    static func observeInterruptions(_ handler: @escaping @MainActor (String, RemoteCommand?) -> Void) {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            Task { @MainActor in
                switch type {
                case .began:
                    handler("interruption.began", .pause)
                case .ended:
                    handler("interruption.ended", options.contains(.shouldResume) ? .play : nil)
                @unknown default:
                    break
                }
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            guard let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
                  reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in handler("route.oldDeviceUnavailable", .pause) }
        }
    }
}
