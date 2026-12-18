import Foundation

/// Retry a stalled release once. Only an automatic choice can switch to another release.
/// AppState takes the resume position from the engine's confirmed time when switching.
public struct StallRecoveryController: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case retryCurrentSource
        case switchToAlternativeSource
        case surfaceManualSourcePicker
    }

    public private(set) var isManuallySelectedSource = false
    public private(set) var isExhausted = false
    private var retried = false
    private var switched = false
    private var isRecovering = false
    private var stalledSince: TimeInterval?
    private var lastBufferingPercent: Int?
    private var wasSeeking = false

    public mutating func recordManualSelection() {
        self = Self()
        isManuallySelectedSource = true
    }

    public mutating func finishRecoveryAttempt(exhausted: Bool = false) {
        isRecovering = false
        stalledSince = nil
        lastBufferingPercent = nil
        if exhausted { isExhausted = true }
    }

    /// Failed starts and persistent stalls share one automatic switch per episode.
    public mutating func tryAlternative() -> Bool {
        guard !isManuallySelectedSource, !switched else { return false }
        switched = true
        isRecovering = true
        return true
    }

    public mutating func evaluate(
        now: TimeInterval,
        status: PlaybackStatus,
        isPaused: Bool,
        isScrubbing: Bool,
        isSeeking: Bool,
        eofReached: Bool,
        bufferingPercent: Int?,
        supportsSourceSwitching: Bool
    ) -> Action {
        guard !isRecovering, !isExhausted else { return .none }
        let newSeek = isSeeking && !wasSeeking
        wasSeeking = isSeeking
        guard supportsSourceSwitching, !isPaused, !isScrubbing, !eofReached, status == .buffering || isSeeking else {
            stalledSince = nil
            lastBufferingPercent = nil
            return .none
        }

        // A fresh seek or a rising mpv cache gets a full grace period.
        if newSeek {
            stalledSince = now
            lastBufferingPercent = bufferingPercent
        } else if let percent = bufferingPercent {
            if let previous = lastBufferingPercent, percent > previous { stalledSince = now }
            lastBufferingPercent = percent
        }
        guard let start = stalledSince else {
            stalledSince = now
            return .none
        }
        guard now - start >= 18 else { return .none }

        if !retried {
            retried = true
            isRecovering = true
            return .retryCurrentSource
        }
        if tryAlternative() { return .switchToAlternativeSource }
        isExhausted = true
        return .surfaceManualSourcePicker
    }
}
