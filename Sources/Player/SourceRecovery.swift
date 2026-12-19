import Foundation

/// Remember failed opens for one episode, even across a user-initiated Retry.
/// Manual picks can still open any listed release.
struct ReleaseAttempts {
    private(set) var failed: Set<String> = []

    func untried(in sources: [Release], excluding current: Release? = nil) -> Release? {
        sources.first { $0.id != current?.id && !failed.contains($0.id) }
    }

    /// After exhausting the list, try newly returned releases before repeating any.
    mutating func firstAfterLookup(in sources: [Release]) -> Release? {
        if let next = untried(in: sources) { return next }
        guard let first = sources.first else { return nil }
        failed.removeAll()
        return first
    }

    mutating func recordFailure(_ source: Release) {
        failed.insert(source.id)
    }

    /// At most three distinct opens per Play or Retry. The final one keeps its full timeout.
    func alternative(to source: Release, in sources: [Release], attempt: Int) -> Release? {
        guard attempt < 3 else { return nil }
        return untried(in: sources, excluding: source)
    }
}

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

    var canTryAlternative: Bool { !isManuallySelectedSource && !switched }

    /// A bounded run of failed opens and a persistent stall share one recovery.
    public mutating func tryAlternative() -> Bool {
        guard canTryAlternative else { return false }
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
