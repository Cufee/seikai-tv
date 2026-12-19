import Foundation

/// One choice per quality, preserving the server's order among equivalent releases.
/// Keep the actual playing file for its row, even if a refreshed list omits it.
struct ReleaseQualities {
    private(set) var byResolution: [String: Release] = [:]
    let playing: String?

    init(sources: [Release], current: Release?, height: Int) {
        for source in sources where source.id != current?.id {
            guard let label = source.videoResolution, byResolution[label] == nil else { continue }
            byResolution[label] = source
        }
        playing = (100...9999).contains(height) ? "\(height)p" : current?.videoResolution
        if let current, let playing { byResolution[playing] = current }
    }

    func menu(preferred: String?) -> PlayerQuality? {
        guard !byResolution.isEmpty else { return nil }
        let labels = byResolution.keys.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        return PlayerQuality(choices: labels.map { .init(id: $0, title: $0) },
                             selectedID: preferred == playing ? preferred : nil,
                             autoDetail: playing.map { "Playing \($0)" })
    }
}

/// Remember failed opens for one episode, even across a user-initiated Retry.
/// Manual picks can still open any listed release.
struct ReleaseAttempts {
    private(set) var failed: Set<String> = []

    func untried(in sources: [Release], excluding current: Release? = nil) -> Release? {
        sources.first { $0.id != current?.id && !failed.contains($0.id) }
    }

    /// After exhausting the list, try newly returned releases before repeating any.
    mutating func firstAfterLookup(in sources: [Release], preferredResolution: String?) -> Release? {
        // Prefer the first matching release on a fresh Play. Retries and fallback
        // keep the server's order and never repeat a failed release prematurely.
        if failed.isEmpty, let preferredResolution,
           let match = sources.first(where: { $0.canPreferQuality && $0.videoResolution == preferredResolution }) {
            return match
        }
        if let next = untried(in: sources) { return next }
        guard let first = sources.first else { return nil }
        failed.removeAll()
        return first
    }

    mutating func recordFailure(_ source: Release) {
        failed.insert(source.id)
    }

    mutating func replaceFailedStream(_ current: Release?, in sources: [Release]) -> Release? {
        if let current { recordFailure(current) }
        return untried(in: sources)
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
    private var openingBytes: UInt64?
    private var wasSeeking = false

    public mutating func recordManualSelection() {
        self = Self()
        isManuallySelectedSource = true
    }

    public mutating func finishRecoveryAttempt(exhausted: Bool = false) {
        isRecovering = false
        stalledSince = nil
        lastBufferingPercent = nil
        openingBytes = nil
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
        supportsSourceSwitching: Bool,
        openingBytes: UInt64? = nil,
        hasAlternative: Bool = false
    ) -> Action {
        guard !isRecovering, !isExhausted else { return .none }
        let newSeek = isSeeking && !wasSeeking
        wasSeeking = isSeeking
        let opening = openingBytes != nil && (status == .loading || status == .buffering)
        guard supportsSourceSwitching, !isPaused, !isScrubbing, !eofReached, opening || status == .buffering || isSeeking else {
            stalledSince = nil
            lastBufferingPercent = nil
            self.openingBytes = nil
            return .none
        }

        // A session can open without producing a frame. During that phase
        // mpv may have no cache percentage at all. Give a progressing range
        // time to finish, even across a large block of MKV attachments.
        if opening {
            if self.openingBytes != openingBytes {
                self.openingBytes = openingBytes
                stalledSince = now
            }
        } else if self.openingBytes != nil {
            self.openingBytes = nil
            stalledSince = now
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
        // MPV also reports a seek while opening at a saved position.
        // Until the first frame, retrying that same file is still a failed
        // start. Interactive scrubbing is excluded above.
        if opening {
            if now - start >= 8, hasAlternative, tryAlternative() { return .switchToAlternativeSource }
            guard now - start >= 18 else { return .none }
            isExhausted = true
            return .surfaceManualSourcePicker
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
