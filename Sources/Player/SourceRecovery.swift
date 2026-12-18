import Foundation

/// Bounded automatic stall-recovery state machine for video playback.
///
/// Design invariants:
/// - Brief buffering, user pauses, active scrubbing, and active download/cache progress reset the stall clock.
/// - Manual seeks get a fresh stall window so seeking into unbuffered pieces never falsely triggers recovery.
/// - Retries the current source ONCE first, then tries at
///   most ONE alternative release of the same episode when the source was auto-selected.
/// - Never silently overrides a manually chosen source: retries that manual source once, then keeps it and
///   surfaces the remote-accessible Change Source prompt.
/// - Tracks `lastConfirmedPlayhead` only while playback is genuinely advancing so recovery resumes accurately
///   and never marks watched or advances to the next episode.
public struct StallRecoveryController: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case retryCurrentSource(resumeAt: Double)
        case switchToAlternativeSource(resumeAt: Double)
        case surfaceManualSourcePicker
    }

    public let stallThresholdSeconds: TimeInterval
    public let maxCurrentSourceRetries: Int
    public let maxAutomaticSourceSwitches: Int

    public private(set) var lastConfirmedPlayhead: Double = 0
    public private(set) var isManuallySelectedSource = false
    public private(set) var currentSourceRetries = 0
    public private(set) var automaticSourceSwitches = 0
    public private(set) var isRecovering = false
    public private(set) var isExhausted = false

    private var stalledSince: TimeInterval?
    private var lastAdvancedTime: Double = 0
    private var lastBufferingPercent: Int?
    private var lastObservedSeekState = false

    public init(
        stallThresholdSeconds: TimeInterval = 18.0,
        maxCurrentSourceRetries: Int = 1,
        maxAutomaticSourceSwitches: Int = 1
    ) {
        self.stallThresholdSeconds = stallThresholdSeconds
        self.maxCurrentSourceRetries = maxCurrentSourceRetries
        self.maxAutomaticSourceSwitches = maxAutomaticSourceSwitches
    }

    /// Resets all recovery state when starting a brand-new episode.
    public mutating func resetForNewEpisode(initialResumeTime: Double = 0) {
        lastConfirmedPlayhead = max(0, initialResumeTime)
        isManuallySelectedSource = false
        currentSourceRetries = 0
        automaticSourceSwitches = 0
        isRecovering = false
        isExhausted = false
        stalledSince = nil
        lastAdvancedTime = max(0, initialResumeTime)
        lastBufferingPercent = nil
        lastObservedSeekState = false
    }


    /// Records a viewer-initiated manual source choice. Automatic recovery will retry it at most once
    /// if it stalls, and will never silently switch away from it.
    public mutating func recordManualSelection() {
        isManuallySelectedSource = true
        currentSourceRetries = 0
        isRecovering = false
        isExhausted = false
        stalledSince = nil
        lastBufferingPercent = nil
    }

    /// Marks the start of a recovery attempt so the monitor does not double-fire while restarting.
    public mutating func beginRecoveryAttempt() {
        isRecovering = true
        stalledSince = nil
        lastBufferingPercent = nil
    }

    /// Marks completion of a recovery attempt (whether it succeeded or failed).
    public mutating func finishRecoveryAttempt(exhausted: Bool = false) {
        isRecovering = false
        stalledSince = nil
        lastBufferingPercent = nil
        if exhausted {
            isExhausted = true
        }
    }

    /// A start that failed outright (the server never handed over a stream): the same single automatic
    /// switch to another release a stall gets, unless the viewer chose this release or it was used up.
    public mutating func failoverAfterFailedStart(resumeAt: Double) -> Action {
        guard !isManuallySelectedSource, automaticSourceSwitches < maxAutomaticSourceSwitches else { return .none }
        automaticSourceSwitches += 1
        beginRecoveryAttempt()
        return .switchToAlternativeSource(resumeAt: resumeAt)
    }

    /// Evaluates one playback-monitor tick.
    public mutating func evaluate(
        now: TimeInterval,
        currentTime: Double,
        status: PlaybackStatus,
        isPaused: Bool,
        isScrubbing: Bool,
        isSeeking: Bool,
        eofReached: Bool,
        bufferingPercent: Int?,
        hasActiveDownloadSpeed: Bool,
        supportsSourceSwitching: Bool
    ) -> Action {
        // Never treat paused, scrubbing, ended, or non-switchable streams as stalls.
        if isPaused || isScrubbing || eofReached || !supportsSourceSwitching {
            stalledSince = nil
            lastBufferingPercent = nil
            lastObservedSeekState = isSeeking
            return .none
        }

        // Actively playing and making forward playhead progress: update confirmed playhead and clear stall state.
        if status == .playing && !isSeeking {
            if currentTime >= 0.5 && (currentTime > lastAdvancedTime + 0.20 || abs(currentTime - lastAdvancedTime) > 1.0) {
                lastAdvancedTime = currentTime
                lastConfirmedPlayhead = currentTime
            } else if currentTime > lastConfirmedPlayhead {
                lastConfirmedPlayhead = currentTime
            }
            stalledSince = nil
            lastBufferingPercent = nil
            lastObservedSeekState = false
            return .none
        }

        // Ignore ticks while a recovery switch is already in flight.
        if isRecovering {
            return .none
        }

        // When a fresh seek starts, restart the stall timer so a normal seek into unbuffered pieces
        // gets a full grace window before being classified as a stall.
        if isSeeking && !lastObservedSeekState {
            lastObservedSeekState = true
            stalledSince = now
            lastBufferingPercent = bufferingPercent
            return .none
        }
        lastObservedSeekState = isSeeking

        // Only evaluate stalls while the player is actually waiting on data.
        guard status == .buffering || isSeeking else {
            stalledSince = nil
            return .none
        }

        // Active download speed or rising mpv cache buffer means the stream IS making progress (brief buffering).
        if hasActiveDownloadSpeed {
            stalledSince = nil
            lastBufferingPercent = bufferingPercent
            return .none
        }
        if let pct = bufferingPercent {
            if let prev = lastBufferingPercent, pct > prev {
                stalledSince = now
                lastBufferingPercent = pct
                return .none
            }
            lastBufferingPercent = pct
        }

        // Start or advance the no-progress stall clock.
        guard let start = stalledSince else {
            stalledSince = now
            return .none
        }
        guard now - start >= stallThresholdSeconds else {
            return .none
        }

        // Real no-progress stall confirmed.
        if isExhausted {
            return .none
        }

        // Step 1: Always retry the current source first.
        if currentSourceRetries < maxCurrentSourceRetries {
            currentSourceRetries += 1
            beginRecoveryAttempt()
            return .retryCurrentSource(resumeAt: lastConfirmedPlayhead)
        }

        // Step 2: If auto-selected, try at most ONE alternative release.
        if !isManuallySelectedSource && automaticSourceSwitches < maxAutomaticSourceSwitches {
            automaticSourceSwitches += 1
            beginRecoveryAttempt()
            return .switchToAlternativeSource(resumeAt: lastConfirmedPlayhead)
        }

        // Exhausted (or manual choice still stalls after retry): keep the manual choice, stop retrying,
        // and surface Change Source to the viewer.
        isExhausted = true
        stalledSince = nil
        return .surfaceManualSourcePicker
    }
}
