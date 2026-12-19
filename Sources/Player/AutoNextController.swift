import Foundation

/// An overlong subtitle can make the container last twice as long as its audio and video.
public enum PlaybackEndReason: Equatable, Sendable {
    case none
    case verifiedAudioVideoEnd
    case networkInterruption
    case userStopped
    case seekedPastEnd

    var blocksCompletion: Bool {
        switch self {
        case .none, .verifiedAudioVideoEnd: false
        case .networkInterruption, .userStopped, .seekedPastEnd: true
        }
    }
}

public struct AutoNextController: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case offered
        case countdown(secondsRemaining: Int)
        case advancing
        case dismissed
    }

    public private(set) var state: State = .idle
    private var countdownCreditsStart: Double?
    private var lastTick: TimeInterval?
    private var grace: TimeInterval = 5

    /// After a backward skip, ignore the old end until the seek is sent and playback leaves EOF.
    private enum Rewind: Sendable {
        case none, awaitingSeek, awaitingClear, awaitingEnd
    }
    private var rewind = Rewind.none

    public mutating func resetForNewEpisode() {
        self = Self()
    }

    public mutating func rewound() {
        switch state {
        case .countdown, .offered: break
        default: return
        }
        state = .idle
        rewind = .awaitingSeek
    }

    /// A skip coalesces, so the seek comes a moment after `rewound()`.
    public mutating func seekSent() {
        if rewind == .awaitingSeek { rewind = .awaitingClear }
    }

    /// If the seek never reached the player, the end that was reached still counts.
    public mutating func rewindCancelled() {
        if rewind == .awaitingSeek { rewind = .none }
    }

    public mutating func dismiss() {
        state = .dismissed
    }

    // The engine can report an interrupted end between the final tick and the queued advance.
    mutating func cancelIfInterrupted(_ reason: PlaybackEndReason) -> Bool {
        guard reason.blocksCompletion else { return false }
        if state != .dismissed { state = .idle }
        return true
    }

    public mutating func update(
        currentTime: Double,
        duration: Double,
        isPaused: Bool,
        eofReached: Bool,
        hasNextEpisode: @autoclosure () -> Bool,
        autoPlayEnabled: Bool,
        endReason: PlaybackEndReason = .none,
        isHeld: Bool = false,
        creditsStart: Double? = nil,
        autoSkipEnabled: Bool = false,
        playbackRate: Double = 1,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard !cancelIfInterrupted(endReason), state != .dismissed, state != .advancing else { return }
        let verifiedEOF = endReason == .verifiedAudioVideoEnd || eofReached
        switch rewind {
        case .awaitingSeek: return
        case .awaitingClear:
            guard !verifiedEOF else { return }
            rewind = .awaitingEnd
        case .none, .awaitingEnd: break
        }

        if isHeld {
            lastTick = nil
            return
        }

        let early = autoSkipEnabled && autoPlayEnabled ? creditsStart : nil
        let target = early ?? duration
        let remaining = verifiedEOF ? 0 : (target - currentTime) / playbackRate
        let nearEnd = duration > 0 && remaining <= 5 && (early != nil || currentTime >= duration * 0.9)
        let inCredits = creditsStart.map { currentTime >= $0 } ?? false
        // Even short credits belong to the skip handler when autoplay is off.
        // An early card would intercept the remote and prevent that skip.
        let skipToEnd = autoSkipEnabled && !autoPlayEnabled && creditsStart != nil
        let canOffer = !isPaused && rewind == .none && !skipToEnd && (nearEnd || inCredits)
        guard verifiedEOF || canOffer, hasNextEpisode() else {
            state = .idle
            return
        }
        guard autoPlayEnabled, nearEnd || verifiedEOF else {
            state = .offered
            return
        }

        // The playhead controls the boundary. A late timing or faster rate
        // must still leave five visible seconds for Back to cancel.
        if case .countdown = state, countdownCreditsStart == early {
            if let lastTick { grace -= max(0, now - lastTick) }
        } else {
            countdownCreditsStart = early
            grace = 5
        }
        lastTick = now
        let seconds = max(remaining, grace)
        if seconds <= 0 && (verifiedEOF || (early != nil && inCredits)) {
            state = .advancing
        } else {
            state = .countdown(secondsRemaining: max(1, Int(ceil(seconds))))
        }
    }
}

/// Save periodically and once when the episode crosses the completion threshold.
public struct ContinuityController: Sendable {
    public let resumeMaxFraction = 0.90
    private var lastSyncWallTime: TimeInterval?
    private var hasMarkedComplete = false

    public mutating func resetForNewEpisode() {
        lastSyncWallTime = nil
        hasMarkedComplete = false
    }

    public func recommendedResumeTime(from item: ContinuityWatchHistoryItem?) -> Double {
        guard let item, item.duration > 0, item.currentTime > 5 else { return 0 }
        return item.currentTime / item.duration < resumeMaxFraction ? item.currentTime : 0
    }

    public mutating func shouldSave(
        currentTime: Double,
        duration: Double,
        nowWallTime: TimeInterval,
        endReason: PlaybackEndReason = .none
    ) -> Bool {
        guard duration > 0 else { return false }
        let due = lastSyncWallTime.map { nowWallTime - $0 >= 15 } ?? (currentTime >= 1)
        if due { lastSyncWallTime = nowWallTime }

        let verifiedEnd = endReason == .verifiedAudioVideoEnd && currentTime >= 1
        if !hasMarkedComplete, !endReason.blocksCompletion, currentTime / duration >= 0.85 || verifiedEnd {
            hasMarkedComplete = true
            return true
        }
        return due
    }
}
