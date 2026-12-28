import AVFoundation
import Foundation
import QuartzCore

/// Pluggable player backend: what the shared player needs (`PlayerEngine`, from TVPlayerKit) plus what
/// Seikai's playback logic uses. The engine owns its video surface (`makeVideoSurface`), so an `AVPlayer`
/// or an mpv handle never leaks into the UI. Conforming classes are `@Observable`; views read these
/// properties directly.
@MainActor
public protocol PlaybackEngine: PlayerEngine, MatchedPlayer {
    var engineName: String { get }
    var duration: Double { get }
    /// Why playback ended or stopped; distinguishes natural A/V end (even on subtitle-inflated MKVs)
    /// from truncated network streams, manual stops, and seeks past end.
    var endReason: PlaybackEndReason { get }
    /// True A/V track duration when known to be shorter than a subtitle-inflated container duration.
    var effectiveAudioVideoDuration: Double? { get }
    var ttffMs: Int? { get }
    /// True once this load has actually played. A seek request alone isn't playback.
    var positionConfirmed: Bool { get }
    /// The last position safe to save or retry from. Unlike the UI's currentTime, this
    /// must not follow a seek target until the player has actually reached it.
    var confirmedTime: Double? { get }
    /// True while the engine is actively executing a seek.
    var isSeeking: Bool { get }
    var videoDimensions: String? { get }
    var videoHeight: Int { get }
    var streamDetails: [String] { get }
    var lastError: String? { get }
    var rate: Float { get }
    /// A requested pause survives a failed stream, but failure alone never requests one.
    var pauseRequested: Bool { get }
    /// Refresh rate and dynamic range of the loaded video, for tvOS "Match Content". Nil until known.
    var preferredDisplayCriteria: DisplayCriteria? { get }

    /// Pre-warms heavy GPU/decoder resources off the critical playback path (no-op if not needed).
    func warmup()
    func setRate(_ rate: Float)
    func load(url: URL, headers: [String: String], startTime: Double, length: Int64?, etag: String?, startPaused: Bool)
    var receivedBytes: UInt64? { get }
    /// While Seikai is in the background nothing may start sound: loads and retries start paused and
    /// Play does nothing.
    func setBackgrounded(_ backgrounded: Bool)
    func stop()
}

public extension PlaybackEngine {
    func load(url: URL, headers: [String: String] = [:], startTime: Double = 0, length: Int64? = nil, etag: String? = nil) {
        load(url: url, headers: headers, startTime: startTime, length: length, etag: etag, startPaused: false)
    }
    var receivedBytes: UInt64? { nil }
    func setGain(_ gain: Double) {}
    var playingAudio: PlayingAudio? { nil }
    var bufferedSeconds: Double { 0 }
    func setBackgrounded(_ backgrounded: Bool) {}
    func warmup() {}
    var positionConfirmed: Bool { ttffMs != nil }
    var confirmedTime: Double? { positionConfirmed ? currentTime : nil }
    var isSeeking: Bool { false }
    var videoHeight: Int { 0 }
    var streamDetails: [String] { [videoDimensions].compactMap { $0 } }
    /// True from `load` until the first frame of that video is on screen.
    var isAwaitingFirstFrame: Bool {
        ttffMs == nil && (status == .loading || status == .buffering)
    }
    /// Display duration preferring verified A/V track duration over subtitle-inflated container metadata.
    var displayDuration: Double {
        if let av = effectiveAudioVideoDuration, av > 0 {
            return duration > 0 ? min(duration, av) : av
        }
        return duration
    }
}

/// Native AVFoundation implementation with accurate TTFF measurement, track selection, and EOF detection.
@MainActor
@Observable
public final class AVPlayerPlaybackEngine: PlaybackEngine {
    public let engineName = "AVFoundation (AVPlayer)"

    public private(set) var status: PlaybackStatus = .idle
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var isPaused: Bool = true
    public private(set) var eofReached: Bool = false
    public private(set) var endReason: PlaybackEndReason = .none
    public private(set) var effectiveAudioVideoDuration: Double?
    public private(set) var audioTracks: [MediaTrack] = []
    public private(set) var subtitleTracks: [MediaTrack] = []
    public private(set) var ttffMs: Int?
    public private(set) var videoDimensions: String?
    public private(set) var lastError: String?
    public private(set) var rate: Float = 1.0
    public private(set) var preferredDisplayCriteria: DisplayCriteria?

    private let player = AVPlayer()
    private let headphones = HeadphonePlayback()
    // AVPlayer can report .paused before the route loss reaches us. Keep the requested state separately.
    public private(set) var pauseRequested = false
    private var backgrounded = false

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var loadStartedAt: Date?
    private var pendingStartTime: Double = 0

    public init() {
        player.automaticallyWaitsToMinimizeStalling = true
        installPeriodicObserver()
    }

    isolated deinit {
        headphones.stop()
        cleanupItemObservers()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    public func load(url: URL, headers: [String: String], startTime: Double, length: Int64?, etag: String?, startPaused: Bool) {
        cleanupItemObservers()
        pauseRequested = startPaused || backgrounded
        isPaused = pauseRequested
        if pauseRequested { player.pause() }
        loadStartedAt = Date()
        pendingStartTime = startTime
        ttffMs = nil
        lastError = nil
        eofReached = false
        endReason = .none
        effectiveAudioVideoDuration = nil
        currentTime = startTime
        duration = 0
        audioTracks = []
        subtitleTracks = []
        videoDimensions = nil
        preferredDisplayCriteria = nil
        status = .loading

        var options: [String: Any] = [:]
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                self?.handleItemStatusChange(item)
            }
        }

        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                self?.handleTimeControlStatus(player.timeControlStatus)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item else { return }
                self.handleEOF()
            }
        }

        player.replaceCurrentItem(with: item)
        player.defaultRate = rate
        headphones.start(isPlaying: { [weak self] in
            guard let self, let item = self.player.currentItem, item.status != .failed,
                  !self.eofReached else { return nil }
            return !self.pauseRequested
        }, setPlaying: { [weak self] playing in
            if playing { self?.play() } else { self?.pause() }
        })
        if !pauseRequested { player.play() }
    }

    private func handleItemStatusChange(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            // A replacement opened paused may never send a timeControlStatus change.
            if pauseRequested { status = .paused }
            let sec = item.duration.seconds
            if sec.isFinite && sec > 0 {
                duration = sec
            }
            if pendingStartTime > 0 {
                let target = CMTime(seconds: pendingStartTime, preferredTimescale: 600)
                pendingStartTime = 0
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if item.presentationSize != .zero {
                videoDimensions = "\(Int(item.presentationSize.width))×\(Int(item.presentationSize.height))"
            }
            Task { await refreshTracks(for: item) }
            #if os(tvOS)
            Task { [weak self] in
                let criteria = try? await item.asset.load(.preferredDisplayCriteria)
                guard let self, self.player.currentItem === item else { return }
                self.preferredDisplayCriteria = criteria
            }
            #endif
        case .failed:
            let err = item.error?.localizedDescription ?? "AVPlayerItem failed to load"
            lastError = err
            status = .failed(err)
            isPaused = true
        case .unknown:
            status = .loading
        @unknown default:
            break
        }
    }

    private func handleTimeControlStatus(_ tc: AVPlayer.TimeControlStatus) {
        guard player.currentItem != nil else { return }
        switch tc {
        case .playing:
            isPaused = false
            status = .playing
            if ttffMs == nil, let started = loadStartedAt {
                ttffMs = Int(Date().timeIntervalSince(started) * 1000)
            }
        case .paused:
            isPaused = true
            if !eofReached, case .failed = status {
                // keep failed
            } else if !eofReached {
                status = .paused
            }
        case .waitingToPlayAtSpecifiedRate:
            if case .failed = status { return }
            status = .buffering
        @unknown default:
            break
        }
    }

    private func handleEOF() {
        headphones.cancelResume()
        eofReached = true
        endReason = .verifiedAudioVideoEnd
        isPaused = true
        if duration > 0 {
            currentTime = duration
        }
        status = .ended
    }

    private func installPeriodicObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = sec
                    if self.ttffMs == nil && sec > 0.01, let started = self.loadStartedAt {
                        self.ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                    }
                }
                if let item = self.player.currentItem {
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    if self.videoDimensions == nil && item.presentationSize != .zero {
                        self.videoDimensions = "\(Int(item.presentationSize.width))×\(Int(item.presentationSize.height))"
                    }
                }
            }
        }
    }

    private func refreshTracks(for item: AVPlayerItem) async {
        let asset = item.asset
        var audios: [MediaTrack] = []
        var subs: [MediaTrack] = []

        if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                audios.append(MediaTrack(
                    id: "audio-\(idx)",
                    title: opt.displayName,
                    languageCode: opt.extendedLanguageTag ?? opt.locale?.identifier,
                    isSelected: opt == selected,
                    isSubtitle: false
                ))
            }
        }

        if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                subs.append(MediaTrack(
                    id: "sub-\(idx)",
                    title: opt.displayName,
                    languageCode: opt.extendedLanguageTag ?? opt.locale?.identifier,
                    isSelected: opt == selected,
                    isSubtitle: true
                ))
            }
        }

        audioTracks = audios
        subtitleTracks = subs
    }

    public func makeVideoSurface() -> PlatformView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    public func setRate(_ rate: Float) {
        self.rate = rate
        player.defaultRate = rate
        if !isPaused {
            player.rate = rate
        }
    }

    public func setBackgrounded(_ backgrounded: Bool) {
        self.backgrounded = backgrounded
        if backgrounded { pause() }
    }

    public func play() {
        headphones.cancelResume()
        guard !backgrounded else { return }
        pauseRequested = false
        player.defaultRate = rate
        player.play()
        isPaused = false
    }

    public func pause() {
        headphones.cancelResume()
        pauseRequested = true
        player.pause()
        isPaused = true
    }

    public func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        eofReached = false
        endReason = .none
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    public func seekRelative(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    public func selectAudioTrack(id: String) {
        guard let item = player.currentItem,
              let idx = Int(id.replacingOccurrences(of: "audio-", with: "")) else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  group.options.indices.contains(idx) else { return }
            item.select(group.options[idx], in: group)
            await refreshTracks(for: item)
        }
    }

    public func selectSubtitleTrack(id: String?) {
        guard let item = player.currentItem else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            if let id, let idx = Int(id.replacingOccurrences(of: "sub-", with: "")),
               group.options.indices.contains(idx) {
                item.select(group.options[idx], in: group)
            } else {
                item.select(nil, in: group)
            }
            await refreshTracks(for: item)
        }
    }

    public func stop() {
        headphones.stop()
        pauseRequested = false
        player.pause()
        cleanupItemObservers()
        player.replaceCurrentItem(with: nil)
        status = .idle
        isPaused = true
        currentTime = 0
        duration = 0
        eofReached = false
        endReason = .userStopped
        effectiveAudioVideoDuration = nil
    }

    private func cleanupItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        rateObservation?.invalidate()
        rateObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
