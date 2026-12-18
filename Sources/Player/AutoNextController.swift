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
        case countdown(secondsRemaining: Int)
        case advancing
        case dismissed
    }

    public private(set) var state: State = .idle

    /// After a backward skip, ignore the old end until the seek is sent and playback leaves EOF.
    private enum Rewind: Sendable {
        case none, awaitingSeek, awaitingClear, awaitingEnd
    }
    private var rewind = Rewind.none

    public mutating func resetForNewEpisode() {
        state = .idle
        rewind = .none
    }

    public mutating func rewound() {
        guard case .countdown = state else { return }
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
        isHeld: Bool = false
    ) {
        guard !cancelIfInterrupted(endReason), autoPlayEnabled, state != .dismissed, state != .advancing else { return }
        let verifiedEOF = endReason == .verifiedAudioVideoEnd || eofReached
        switch rewind {
        case .awaitingSeek: return
        case .awaitingClear:
            guard !verifiedEOF else { return }
            rewind = .awaitingEnd
        case .none, .awaitingEnd: break
        }

        let progress = duration > 0 ? currentTime / duration : 0
        switch state {
        case .idle:
            // Only look through the queue when a countdown could actually start.
            let nearEnd = progress >= 0.92 && duration - currentTime <= 12
            if verifiedEOF || (nearEnd && !isPaused && rewind == .none), hasNextEpisode() {
                state = .countdown(secondsRemaining: 5)
            }
        case .countdown:
            // Opening a panel or answering Still Watching can pause playback without cancelling Up Next.
            if !verifiedEOF && ((isPaused && !isHeld) || (duration > 0 && progress < 0.87)) {
                state = .idle
            }
        case .advancing, .dismissed: break
        }
    }

    /// True only on the tick that finishes the countdown.
    public mutating func tickCountdownSecond() -> Bool {
        guard case .countdown(let seconds) = state else { return false }
        state = seconds == 1 ? .advancing : .countdown(secondsRemaining: seconds - 1)
        return seconds == 1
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
