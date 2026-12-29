import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import TVPlayerSound
import os
#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

/// Guards MoltenVK against transient 1x1 drawable allocations during layout transitions. Each
/// platform's `MPVMetalHostView` is backed by one.
/// Where a start, a resume and an end landed, without the stream's address (it can carry a token):
/// `log show --info --predicate 'subsystem == "org.example.seikai" AND category == "playback"'`.
let playbackLog = Logger(subsystem: "org.example.seikai", category: "playback")

final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

/// Safe weak indirection for libmpv's C wakeup callback so asynchronous main-queue drains
/// can never dereference a deallocated engine.
private final class MPVWakeupBox: @unchecked Sendable {
    weak var engine: MPVPlaybackEngine?
    init(_ engine: MPVPlaybackEngine) { self.engine = engine }
}

/// Top-level nonisolated C callback invoked from libmpv's background threads (Swift 6 inserts a
/// MainActor assertion on closures defined inside a @MainActor type).
private func mpvWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let box = Unmanaged<MPVWakeupBox>.fromOpaque(ctx).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            box.engine?.drainEvents()
        }
    }
}

/// Production libmpv playback engine backed by upstream MPVKit (`vo=gpu-next`, MoltenVK,
/// VideoToolbox hardware decode, and GPU-composited `libass` subtitle rendering).
///
/// Key properties:
/// - Lazy initialization: zero Vulkan/MoltenVK startup cost during app launch; initializes once
///   on first player presentation or `load()`, then stays warm across episode switches (~126 ms LAN).
/// - Cleanly handles Matroska (.mkv), HEVC 10-bit, FLAC/Opus/E-AC-3/AAC, and styled ASS/SSA.
/// - Distinguishes verified natural A/V end (even on subtitle-inflated MKVs where `currentTime` is
///   ~50% of container duration) from truncated HTTP streams and manual seeks past end.
@MainActor
@Observable
public final class MPVPlaybackEngine: PlaybackEngine {
    public let engineName = "libmpv (gpu-next · VideoToolbox)"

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
    public private(set) var bufferingPercent: Int?
    public private(set) var isSeeking: Bool = false
    public private(set) var videoDimensions: String?
    public private(set) var lastError: String?
    public private(set) var rate: Float = 1.0
    public private(set) var preferredDisplayCriteria: DisplayCriteria?
    public var onPositionChange: (@MainActor () -> Void)?
    public var onUnauthorized: (@MainActor () -> Void)?

    private let surfaceView: MPVMetalHostView
    private var mpv: OpaquePointer?
    private var wakeupBox: Unmanaged<MPVWakeupBox>?
    private let mediaStream = MediaStream()
    private var mediaStreamRegistered = false
    private let headphones = HeadphonePlayback()
    // mpv's pause notifications can lag commands or still describe the previous file.
    public private(set) var pauseRequested = false

    private var loadStartedAt: Date?
    private var isHTTP = false
    private var loadedStartTime: Double = 0
    private var initialFileSize: Int64 = 0
    private var loadPending = false
    private var backgrounded = false
    private var fileStarted = false
    /// FILE_LOADED arrived for the current load (an end before it belongs to the previous file).
    private var fileLoaded = false
    /// Seconds the playhead advanced under playback since the load, from small steps only (seek jumps
    /// don't count). The evidence that this load really played.
    private var playedSeconds: Double = 0
    private var lastProgressPos: Double?
    private var userSought = false
    public var positionConfirmed: Bool { playedSeconds >= 1.0 }
    public private(set) var confirmedTime: Double?
    // The observed seeking flag can lag the command and clear before a frame is ready.
    // Require mpv's SEEK -> PLAYBACK_RESTART pair, not just a time-pos change.
    private enum PendingSeek { case requested, seeking }
    private var pendingSeek: PendingSeek?
    private var isActivePlayback = false
    private var lastTimePublishAt = Date.distantPast
    private var lastManualSeekAt: Date?
    private var lastManualSeekTarget: Double?
    private var lastSkipSeekAt: Date?
    private var lastSkipSeekTarget: Double?
    private var lastNetworkErrorAt: Date?
    private var videoWidth: Int = 0
    public private(set) var videoHeight: Int = 0
    private var containerFPS: Double = 0
    private var videoPrimaries: String = ""
    private var videoGamma: String = ""
    private var videoCodec: String?
    private var audioCodec: String?
    private var audioStream: Int?
    private var audioLayout: String?
    private var cachedSeconds: Double = 0
    private var cacheIsFull = false

    public var streamDetails: [String] {
        let fps = containerFPS > 0 ? "\(containerFPS.formatted(.number.precision(.fractionLength(0...3)))) fps" : nil
        return [videoDimensions, videoCodec, fps, audioCodec].compactMap { $0 }
    }

    private enum PropTag: UInt64 {
        case timePos = 1
        case duration = 2
        case pause = 3
        case pausedForCache = 4
        case eofReached = 5
        case speed = 6
        case trackCount = 7
        case aid = 8
        case sid = 9
        case videoW = 10
        case videoH = 11
        case containerFPS = 12
        case primaries = 13
        case gamma = 14
        case cacheBufferingState = 15
        case seeking = 16
        case audioStream = 17
        case audioLayout = 18
        case cachedSeconds = 19
        case cacheIsFull = 20
    }

    public init() {
        let bounds = PlatformScreen.bounds
        let initialFrame = bounds.width > 1 && bounds.height > 1
            ? bounds
            : CGRect(x: 0, y: 0, width: 1920, height: 1080)
        self.surfaceView = MPVMetalHostView(frame: initialFrame)
    }

    isolated deinit {
        headphones.stop()
        mediaStream.cancel()
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
        }
        wakeupBox?.release()
    }

    /// Explicitly destroys the underlying mpv instance (useful for short-lived diagnostic probes).
    public func shutdown() {
        headphones.stop()
        pauseRequested = false
        guard let mpv else { return }
        mediaStream.cancel()
        resetConfirmation()
        self.mpv = nil
        mpv_set_wakeup_callback(mpv, nil, nil)
        mpv_terminate_destroy(mpv)
        wakeupBox?.release()
        wakeupBox = nil
        isActivePlayback = false
        status = .idle
        isPaused = true
    }

    public func makeVideoSurface() -> PlatformView {
        ensureInitialized()
        if surfaceView.superview != nil {
            surfaceView.removeFromSuperview()
        }
        return surfaceView
    }

    public func warmup() {
        ensureInitialized()
    }

    // MARK: - Playback Controls

    private func resetConfirmation() {
        playedSeconds = 0
        lastProgressPos = nil
        confirmedTime = nil
        pendingSeek = nil
    }

    public var receivedBytes: UInt64? { mediaStream.reader?.receivedBytes }

    public func load(url: URL, headers: [String: String], startTime: Double, length: Int64?, etag: String?, startPaused: Bool) {
        pauseRequested = startPaused
        resetConfirmation()
        ensureInitialized()
        guard let mpv else {
            let msg = "Failed to initialize libmpv playback engine."
            lastError = msg
            status = .failed(msg)
            return
        }

        mediaStream.cancel()
        loadStartedAt = Date()
        isHTTP = url.scheme?.lowercased().hasPrefix("http") == true
        loadedStartTime = startTime
        initialFileSize = 0
        loadPending = true
        fileStarted = false
        fileLoaded = false
        userSought = false
        isActivePlayback = true
        lastManualSeekAt = nil
        lastManualSeekTarget = nil
        lastSkipSeekAt = nil
        lastSkipSeekTarget = nil
        lastNetworkErrorAt = nil
        lastTimePublishAt = .distantPast

        ttffMs = nil
        bufferingPercent = nil
        isSeeking = false
        lastError = nil
        eofReached = false
        endReason = .none
        effectiveAudioVideoDuration = nil
        currentTime = max(0, startTime)
        duration = 0
        audioTracks = []
        subtitleTracks = []
        resetStreamDetails()
        isPaused = pauseRequested || backgrounded
        status = .loading
        headphones.start(isPlaying: { [weak self] in
            guard let self, self.isActivePlayback, self.endReason == .none, self.lastError == nil else { return nil }
            // Backgrounding temporarily silences a pending load without changing play intent.
            return !self.pauseRequested
        }, setPlaying: { [weak self] playing in
            if playing { self?.resume(claimAudio: false) } else { self?.pause() }
        })

        // Don't give mpv global headers: it could reuse them on redirects, auxiliary
        // resources or the next file. Keep its native path for ordinary fixtures.
        let source: String
        if headers.isEmpty {
            source = url.absoluteString
        } else {
            guard mediaStreamRegistered, let reader = MediaRangeReader(url: url, headers: headers, length: length, etag: etag, onFailure: { [weak self] reader in
                guard let self, self.isActivePlayback, self.mediaStream.reader === reader else { return }
                self.failMediaStream()
            }) else {
                failMediaStream()
                return
            }
            source = mediaStream.prepare(reader)
        }

        if startTime > 0.5 {
            mpv_set_property_string(mpv, "start", String(format: "+%.3f", startTime))
        } else {
            mpv_set_property_string(mpv, "start", "none")
        }
        playbackLog.info("load start=\(startTime, format: .fixed(precision: 1)) kind=\(url.isFileURL ? "file" : "http", privacy: .public)")

        var speedVal = Double(rate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speedVal)

        if pauseRequested || backgrounded { mpv_set_property_string(mpv, "pause", "yes") }
        runCommand(["loadfile", source, "replace"])
        // Unpause AFTER loadfile (and again on FILE_LOADED) so keep-open=yes EOF pause on the
        // previous episode can never leave an in-place next episode paused at 0:00.
        mpv_set_property_string(mpv, "pause", pauseRequested || backgrounded ? "yes" : "no")
    }

    public func setRate(_ rate: Float) {
        self.rate = rate
        guard let mpv else { return }
        var speedVal = Double(rate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speedVal)
    }

    public func setBackgrounded(_ backgrounded: Bool) {
        self.backgrounded = backgrounded
        if backgrounded, isActivePlayback, !fileLoaded, let mpv {
            // Still loading: hold it paused, but it is loading, not paused.
            mpv_set_property_string(mpv, "pause", "yes")
            isPaused = true
        } else if backgrounded {
            pause()
        } else if isActivePlayback, !fileLoaded, !pauseRequested, lastError == nil, let mpv {
            // Back before the stream arrived: the viewer is watching it load, so it starts when it
            // comes, as any start does. One that loaded while away waits paused for Play.
            isPaused = false
            mpv_set_property_string(mpv, "pause", "no")
        }
    }

    public func setGain(_ gain: Double) {
        MPVSound.level.set(decibels: gain)
    }

    public var playingAudio: PlayingAudio? {
        guard fileLoaded, let audioStream, let audioLayout else { return nil }
        return PlayingAudio(stream: audioStream, layout: audioLayout)
    }

    public var bufferedSeconds: Double { !isActivePlayback ? 0 : cacheIsFull ? .infinity : cachedSeconds }

    public func play() {
        headphones.cancelResume()
        resume(claimAudio: true)
    }

    // HeadphonePlayback already reactivated the audio session before asking us to resume.
    private func resume(claimAudio: Bool) {
        guard let mpv, !backgrounded else { return }
        pauseRequested = false
        if eofReached {
            // Replay from start if user hits Play after natural EOF.
            eofReached = false
            endReason = .none
            requestSeek(to: 0)
        }
        mpv_set_property_string(mpv, "pause", "no")
        isPaused = false
        if case .paused = status { status = .playing }
        if claimAudio { NowPlayingCoordinator.shared.reassertAudioSession() }
    }

    public func pause() {
        headphones.cancelResume()
        pauseRequested = true
        guard let mpv else { return }
        mpv_set_property_string(mpv, "pause", "yes")
        isPaused = true
        lastProgressPos = nil
        if isActivePlayback, !eofReached, case .failed = status {
            // keep failed
        } else if isActivePlayback, !eofReached {
            status = .paused
            if pendingSeek == nil { onPositionChange?() }
        }
    }

    public func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    private func requestSeek(to target: Double) {
        pendingSeek = fileLoaded ? .requested : nil
        lastProgressPos = nil
        currentTime = target
        runCommand(["seek", String(format: "%.3f", target), "absolute+exact"])
    }

    public func seek(to seconds: Double) {
        guard mpv != nil else { return }
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        eofReached = false
        endReason = .none
        lastManualSeekAt = Date()
        lastManualSeekTarget = clamped
        userSought = true
        lastSkipSeekAt = nil
        lastSkipSeekTarget = nil
        requestSeek(to: clamped)
    }

    public func seekForSkip(to seconds: Double) {
        guard mpv != nil else { return }
        let effectiveMax = displayDuration > 0 ? displayDuration : duration
        let clamped = max(0, effectiveMax > 0 ? min(effectiveMax, seconds) : seconds)
        eofReached = false
        endReason = .none
        lastManualSeekAt = nil
        lastManualSeekTarget = nil
        lastSkipSeekAt = Date()
        lastSkipSeekTarget = clamped
        userSought = true
        requestSeek(to: clamped)
    }

    public func seekRelative(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    public func selectAudioTrack(id: String) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, "aid", id)
        refreshTracks()
    }

    public func setSubtitlesRaised(_ raised: Bool) {
        guard let mpv else { return }
        // Percent of the picture height for the bottom line of ordinary dialogue: 76 clears the title
        // and scrubber, which start at about 78% (y 845 of 1080). ASS events placed with \pos or
        // \move (signs) keep their authored position.
        mpv_set_property_string(mpv, "sub-pos", raised ? "76" : "100")
    }

    public func redrawSubtitles() {
        guard let mpv, let current = mpv_get_property_string(mpv, "sub-pos") else { return }
        let value = String(cString: current)
        mpv_free(current)
        // A paused mpv draws a frame only when something changes, and a change made while Seikai was in
        // the background drew nothing: step the position away and back so the frame is drawn again.
        mpv_set_property_string(mpv, "sub-pos", value == "99" ? "98" : "99")
        mpv_set_property_string(mpv, "sub-pos", value)
    }

    public func selectSubtitleTrack(id: String?) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, "sid", id ?? "no")
        refreshTracks()
    }

    public func stop() {
        headphones.stop()
        pauseRequested = false
        mediaStream.cancel()
        resetConfirmation()
        setSubtitlesRaised(false)
        isActivePlayback = false
        loadPending = false
        fileStarted = false
        endReason = .userStopped
        eofReached = false
        effectiveAudioVideoDuration = nil
        isPaused = true
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        resetStreamDetails()
        bufferingPercent = nil
        isSeeking = false
        status = .idle
        guard let mpv else { return }
        mpv_set_property_string(mpv, "start", "none")
        runCommand(["stop"])
    }

    // MARK: - Initialization & Event Loop

    private func ensureInitialized() {
        guard mpv == nil else { return }
        guard let handle = mpv_create() else {
            lastError = "mpv_create() returned nil"
            return
        }

        mpv_request_log_messages(handle, "warn")

        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(surfaceView.metalLayer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

        setOption(handle, "vo", "gpu-next")
        setOption(handle, "gpu-api", "vulkan")
        setOption(handle, "gpu-context", "moltenvk")
        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "hwdec-software-fallback", "yes")
        setOption(handle, "video-rotate", "no")
        setOption(handle, "keep-open", "yes")
        #if os(macOS)
        // mpv's own Lua scripts, all unused here. LuaJIT writes machine code for them, and macOS kills an app
        // with the hardened runtime for running it.
        for script in ["ytdl", "load-stats-overlay", "load-console", "load-auto-profiles", "load-select",
                       "load-positioning", "load-commands", "load-context-menu"] {
            setOption(handle, script, "no")
        }
        // mpv 0.41 tries coreaudio first. When that fails to start, it leaves a listener on freed memory, which
        // crashes the app the next time the Mac's sound devices change.
        setOption(handle, "ao", "avfoundation")
        #endif
        // The volume is levelled between mpv and the system, in float samples only.
        MPVSound.start()
        setOption(handle, "audio-format", "float")
        // Tell libmpv's ao_audiounit NOT to set AVAudioSessionCategoryOptionMixWithOthers (which it does
        // whenever audio-exclusive=no). MixWithOthers disqualifies the app from tvOS Now Playing ownership,
        // causing Bluetooth/AirPods play/pause buttons to resume background music instead of controlling Seikai.
        // On the Mac, exclusive means Core Audio hog mode, which takes the output from every other app.
        setOption(handle, "audio-exclusive", PlatformMediaSession.mpvExclusiveAudio ? "yes" : "no")

        // Respect MKV FlagDefault while preferring Japanese audio + English subtitles when unmarked.
        setOption(handle, "subs-match-os-language", "no")
        setOption(handle, "subs-fallback", "yes")
        setOption(handle, "alang", "jpn,ja,eng,en")
        setOption(handle, "slang", "eng,en")

        // Demux cache for both custom and native streams; lavf reconnect is native-only.
        setOption(handle, "cache", "yes")
        setOption(handle, "demuxer-max-bytes", "120MiB")
        setOption(handle, "demuxer-max-back-bytes", "40MiB")
        // With caching enabled, mpv's default cache-secs overrides demuxer-readahead-secs.
        setOption(handle, "cache-secs", "30")
        setOption(handle, "network-timeout", "60")
        setOption(handle, "user-agent", PlatformScreen.userAgent)
        setOption(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=10")

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            let err = String(cString: mpv_error_string(initStatus))
            lastError = "mpv_initialize failed: \(err)"
            mpv_terminate_destroy(handle)
            return
        }

        mediaStreamRegistered = mediaStream.register(on: handle)
        self.mpv = handle

        mpv_observe_property(handle, PropTag.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.pausedForCache.rawValue, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.eofReached.rawValue, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.speed.rawValue, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.trackCount.rawValue, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.aid.rawValue, "aid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.sid.rawValue, "sid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.videoW.rawValue, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.videoH.rawValue, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.containerFPS.rawValue, "container-fps", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.primaries.rawValue, "video-params/primaries", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.gamma.rawValue, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.cacheBufferingState.rawValue, "cache-buffering-state", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.seeking.rawValue, "seeking", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.audioStream.rawValue, "current-tracks/audio/ff-index", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.audioLayout.rawValue, "audio-out-params/channels", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.cachedSeconds.rawValue, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.cacheIsFull.rawValue, "demuxer-cache-idle", MPV_FORMAT_FLAG)

        let box = Unmanaged.passRetained(MPVWakeupBox(self))
        self.wakeupBox = box
        mpv_set_wakeup_callback(handle, mpvWakeupCallback, box.toOpaque())
    }

    fileprivate func drainEvents() {
        guard let mpv else { return }
        while true {
            guard let evPtr = mpv_wait_event(mpv, 0) else { return }
            let ev = evPtr.pointee
            switch ev.event_id {
            case MPV_EVENT_NONE:
                return

            case MPV_EVENT_START_FILE:
                if isActivePlayback {
                    fileStarted = true
                }

            case MPV_EVENT_FILE_LOADED:
                guard isActivePlayback else { break }
                // Reset one-shot start position so future loads start from 0 unless specified.
                mpv_set_property_string(mpv, "start", "none")
                fileLoaded = true
                if loadPending {
                    if backgrounded { pauseRequested = true }
                    mpv_set_property_string(mpv, "pause", pauseRequested ? "yes" : "no")
                }
                let fSize = getInt64("file-size")
                if fSize > 0 { initialFileSize = fSize }
                let dur = getDouble("duration")
                if dur.isFinite && dur > 0 { duration = dur }
                refreshTracks()
                playbackLog.info("file loaded duration=\(self.duration, format: .fixed(precision: 1)) pos=\(self.getDouble("time-pos"), format: .fixed(precision: 1)) size=\(fSize)")

            case MPV_EVENT_SEEK:
                if pendingSeek == .requested { pendingSeek = .seeking }

            case MPV_EVENT_PLAYBACK_RESTART:
                guard isActivePlayback, fileLoaded, endReason == .none, mediaStream.reader?.failure == nil else { break }
                if loadPending {
                    loadPending = false
                    if ttffMs == nil, let started = loadStartedAt {
                        ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                        playbackLog.info("first frame (restart) after \(self.ttffMs ?? 0) ms")
                    }
                }
                refreshTracks()
                let paused = getFlag("pause")
                let buffering = getFlag("paused-for-cache")
                isPaused = paused
                if buffering {
                    status = .buffering
                } else {
                    status = paused ? .paused : .playing
                }
                if !paused {
                    NowPlayingCoordinator.shared.reassertAudioSession()
                }
                if pendingSeek == .seeking, !getFlag("seeking"), !getFlag("eof-reached") {
                    let landed = getDouble("time-pos")
                    guard landed.isFinite, landed >= 0 else { break }
                    pendingSeek = nil
                    currentTime = landed
                    if positionConfirmed {
                        confirmedTime = landed
                        onPositionChange?()
                    }
                }

            case MPV_EVENT_END_FILE:
                guard isActivePlayback, fileStarted,
                      let dataPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) else { break }
                let reason = dataPtr.pointee.reason
                let errCode = dataPtr.pointee.error
                playbackLog.info("end-file reason=\(reason.rawValue) error=\(errCode) pos=\(self.getDouble("time-pos"), format: .fixed(precision: 1)) since-load=\(self.loadStartedAt.map { Date().timeIntervalSince($0) } ?? -1, format: .fixed(precision: 1))")
                if reason == MPV_END_FILE_REASON_ERROR {
                    let errStr = errCode < 0
                        ? String(cString: mpv_error_string(errCode))
                        : "Stream failed to open."
                    handlePlaybackError(errStr)
                } else if reason == MPV_END_FILE_REASON_EOF {
                    handleEOFReached()
                }

            case MPV_EVENT_PROPERTY_CHANGE:
                // Between files, mpv says that there is no sound. Without that, the last file's mix would pass for
                // the next one's until its own is known.
                guard let propPtr = ev.data?.assumingMemoryBound(to: mpv_event_property.self),
                      let tag = PropTag(rawValue: ev.reply_userdata),
                      isActivePlayback || tag == .audioStream || tag == .audioLayout else { break }
                handlePropertyChange(tag: tag, prop: propPtr.pointee)

            case MPV_EVENT_LOG_MESSAGE:
                guard let msgPtr = ev.data?.assumingMemoryBound(to: mpv_event_log_message.self) else { break }
                let prefix = String(cString: msgPtr.pointee.prefix)
                let text = String(cString: msgPtr.pointee.text).trimmingCharacters(in: .whitespacesAndNewlines)
                inspectLogMessage(prefix: prefix, text: text)

            default:
                break
            }
        }
    }

    private func handlePropertyChange(tag: PropTag, prop: mpv_event_property) {
        switch tag {
        case .timePos:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            guard val.isFinite && val >= 0 else { return }
            // A position before this load's FILE_LOADED is the previous file's: it neither shows nor
            // starts anything.
            guard fileLoaded else { return }
            let now = Date()
            if now.timeIntervalSince(lastTimePublishAt) >= 0.10 || abs(val - currentTime) >= 0.25 {
                lastTimePublishAt = now
                currentTime = val
            }
            // A resumed start reads its start second as soon as the file opens, long before a frame on a
            // cold source: only a playhead that has moved past the start is a first frame. Starts at 0 and
            // paused loads get theirs from PLAYBACK_RESTART.
            if ttffMs == nil && val > loadedStartTime + 0.5, let started = loadStartedAt {
                ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                loadPending = false
                playbackLog.info("first frame (playhead) after \(self.ttffMs ?? 0) ms")
            }
            if !loadPending, pendingSeek == nil, !isSeeking, !isPaused, endReason == .none {
                if let last = lastProgressPos, val > last, val - last <= 1.5 {
                    let before = playedSeconds
                    playedSeconds += val - last
                    if positionConfirmed { confirmedTime = val }
                    if before < 1, playedSeconds >= 1 {
                        playbackLog.info("playing: advanced to \(val, format: .fixed(precision: 1)) from start \(self.loadedStartTime, format: .fixed(precision: 1))")
                    }
                }
                lastProgressPos = val
            } else {
                lastProgressPos = nil
            }

        case .duration:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite && val > 0 {
                duration = val
            }

        case .pause:
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let paused = data.assumingMemoryBound(to: Int32.self).pointee != 0
            isPaused = paused
            if case .failed = status { return }
            if eofReached { return }
            if !loadPending {
                status = paused ? .paused : (getFlag("paused-for-cache") ? .buffering : .playing)
            }

        case .pausedForCache:
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let buffering = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if case .failed = status { return }
            if eofReached { return }
            if buffering {
                status = .buffering
            } else if !loadPending {
                bufferingPercent = nil
                status = isPaused ? .paused : .playing
            }

        case .cacheBufferingState:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            let percent = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            // Only meaningful during a stall; mpv leaves the last figure in place afterwards.
            bufferingPercent = status == .buffering && (0...100).contains(percent) ? percent : nil

        case .seeking:
            // A seek into a part of the stream that isn't downloaded yet can take many seconds. It is
            // a stall like any other, so the viewer is told; PLAYBACK_RESTART ends it.
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let seeking = data.assumingMemoryBound(to: Int32.self).pointee != 0
            isSeeking = seeking
            if seeking, !loadPending, !eofReached, status == .playing {
                bufferingPercent = nil
                status = .buffering
            } else if !seeking, !loadPending, !eofReached, status == .buffering, !getFlag("paused-for-cache") {
                status = isPaused ? .paused : .playing
            }

        case .eofReached:
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let reached = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if reached {
                handleEOFReached()
            } else if eofReached {
                eofReached = false
                endReason = .none
            }

        case .speed:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite && val > 0 {
                rate = Float(val)
            }

        case .trackCount, .aid, .sid:
            refreshTracks()

        case .audioStream:
            audioStream = prop.format == MPV_FORMAT_INT64 ? prop.data.map { Int($0.assumingMemoryBound(to: Int64.self).pointee) } : nil

        case .audioLayout:
            audioLayout = prop.format == MPV_FORMAT_STRING
                ? prop.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee.map { String(cString: $0) } : nil

        case .cachedSeconds:
            cachedSeconds = prop.format == MPV_FORMAT_DOUBLE ? prop.data?.assumingMemoryBound(to: Double.self).pointee ?? 0 : 0

        case .cacheIsFull:
            cacheIsFull = prop.format == MPV_FORMAT_FLAG && prop.data?.assumingMemoryBound(to: Int32.self).pointee == 1

        case .videoW:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            videoWidth = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            updateVideoMetadata()

        case .videoH:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            videoHeight = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            updateVideoMetadata()

        case .containerFPS:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let fps = data.assumingMemoryBound(to: Double.self).pointee
            if fps.isFinite && fps > 0 {
                containerFPS = fps
                updateVideoMetadata()
            }

        case .primaries:
            guard prop.format == MPV_FORMAT_STRING, let data = prop.data,
                  let cStr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return }
            videoPrimaries = String(cString: cStr)
            updateVideoMetadata()

        case .gamma:
            guard prop.format == MPV_FORMAT_STRING, let data = prop.data,
                  let cStr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return }
            videoGamma = String(cString: cStr)
            updateVideoMetadata()
        }
    }

    // MARK: - EOF vs Truncated Network Stream Discrimination

    private func inspectLogMessage(prefix: String, text: String) {
        let lower = text.lowercased()
        let isNetworkError =
            lower.contains("http error 4") ||
            lower.contains("http error 5") ||
            lower.contains("error reading http response") ||
            lower.contains("connection reset") ||
            lower.contains("connection refused") ||
            lower.contains("broken pipe") ||
            lower.contains("timed out") ||
            lower.contains("i/o error") ||
            (prefix == "ffmpeg" && lower.contains("http:") && lower.contains("end of file"))

        if isNetworkError {
            lastNetworkErrorAt = Date()
        }
    }

    private func handleEOFReached() {
        guard isActivePlayback else { return }
        // A read error can surface as EOF before the failure callback reaches the main actor.
        if mediaStream.reader?.failure != nil {
            failMediaStream()
            return
        }
        // Before this load's FILE_LOADED, an end is the previous file's arriving late.
        guard fileLoaded else { return }
        headphones.cancelResume()
        if loadPending {
            // The new file ended before its first frame: a failed start.
            failStart("end before the first frame")
            return
        }
        let pos = getDouble("time-pos")
        if pos.isFinite && pos >= 0 {
            currentTime = pos
        }

        // 1. A seek may wait on a distant range longer than the normal EOF grace period.
        if let seekAt = lastManualSeekAt, let target = lastManualSeekTarget,
           pendingSeek != nil || (Date().timeIntervalSince(seekAt) < 1.5 && target >= max(0.5, currentTime - 0.35)) {
            endReason = .seekedPastEnd
            eofReached = false
            isPaused = true
            status = .paused
            return
        }

        // 2. Check for truncated HTTP stream (e.g. HTTP 503/network cut mid-episode where libmpv reports
        //    eof-reached=yes even though byte position stopped well short of the file-size recorded at load).
        let recentNetErr = lastNetworkErrorAt.map { Date().timeIntervalSince($0) < 15.0 } ?? false
        let streamPos = getInt64("stream-pos")
        let fileSize = max(initialFileSize, getInt64("file-size"))
        let incompleteFile = fileSize > 0 && streamPos > 0 && Double(streamPos) < Double(fileSize) * 0.92
        let effectiveDur = effectiveAudioVideoDuration ?? duration
        // A healthy skip-to-end seek can hit EOF directly via container cues without streaming every tail byte;
        // still treat any recent network error as `.networkInterruption`.
        let skipReachedEnd = lastSkipSeekAt.map { Date().timeIntervalSince($0) < 3.0 } == true
            && effectiveDur > 0
            && (lastSkipSeekTarget ?? 0) >= max(0.5, effectiveDur - 2.0)

        if (isHTTP && incompleteFile && !skipReachedEnd) || (recentNetErr && (incompleteFile || currentTime < max(1.0, effectiveDur * 0.85))) {
            handlePlaybackError("Stream interrupted before the episode finished.")
            return
        }

        // 3. An end with no playback behind it, short of the known A/V end, is a failed start.
        let knownEnd = effectiveAudioVideoDuration ?? (duration > 0 ? duration : nil)
        if !skipReachedEnd, !userSought,
           Self.isFailedStart(position: currentTime, playedSeconds: playedSeconds, knownEnd: knownEnd) {
            failStart("end without playback (pos \(String(format: "%.1f", currentTime)), known end \(knownEnd.map { String(format: "%.1f", $0) } ?? "none"))")
            return
        }
        playbackLog.info("end verified: pos \(self.currentTime, format: .fixed(precision: 1)) played \(self.playedSeconds, format: .fixed(precision: 1)) known end \(knownEnd ?? -1, format: .fixed(precision: 1))")

        // 4. Verified natural end of A/V streams (handles normal episodes AND subtitle-inflated MKVs
        //    where genuine A/V end happens at ~50% of container duration).
        if duration > 0 && currentTime > 1.0 && currentTime < duration * 0.85 {
            effectiveAudioVideoDuration = effectiveAudioVideoDuration ?? currentTime
        }
        endReason = .verifiedAudioVideoEnd
        eofReached = true
        isPaused = true
        status = .ended
    }

    /// True when an end can't be the episode finishing: the playhead never advanced under playback and
    /// isn't at the known A/V end (within 2 s). Neither time since load nor a share of the duration
    /// verifies a finish on its own.
    nonisolated static func isFailedStart(position: Double, playedSeconds: Double, knownEnd: Double?) -> Bool {
        if let knownEnd, knownEnd > 0, position >= knownEnd - 2.0 { return false }
        return playedSeconds < 1.0
    }

    private func failStart(_ why: String) {
        playbackLog.info("failed start: \(why, privacy: .public)")
        // Keep the requested start as the position, so nothing downstream reads the failed 0:00 as progress.
        currentTime = max(currentTime, loadedStartTime)
        handlePlaybackError("The stream ended before playback started.")
    }

    private func failMediaStream() {
        let unauthorized = mediaStream.reader?.failure == .unauthorized
        mediaStream.cancel()
        isActivePlayback = false
        runCommand(["stop"])
        handlePlaybackError("The media stream was interrupted or changed.")
        if unauthorized { onUnauthorized?() }
    }

    private func handlePlaybackError(_ detail: String) {
        headphones.cancelResume()
        endReason = .networkInterruption
        eofReached = false
        isPaused = true
        loadPending = false
        lastError = detail
        status = .failed(detail)
    }

    // MARK: - Tracks & Match Content Metadata

    private func resetStreamDetails() {
        videoDimensions = nil
        preferredDisplayCriteria = nil
        videoWidth = 0
        videoHeight = 0
        containerFPS = 0
        videoPrimaries = ""
        videoGamma = ""
        videoCodec = nil
        audioCodec = nil
    }

    private func refreshTracks() {
        let count = Int(getInt64("track-list/count"))

        var audios: [MediaTrack] = []
        var subs: [MediaTrack] = []
        var videoCodec: String?
        var audioCodec: String?
        var maxAVTrackDuration: Double = 0

        for i in 0..<count {
            let type = getString("track-list/\(i)/type")
            if type == "video" || type == "audio" {
                let rawDur = getString("track-list/\(i)/metadata/DURATION")
                let altDur = rawDur.isEmpty ? getString("track-list/\(i)/metadata/duration") : rawDur
                if let parsed = Self.parseMatroskaDuration(altDur), parsed > maxAVTrackDuration {
                    maxAVTrackDuration = parsed
                }
            }
            let selected = getFlag("track-list/\(i)/selected")
            let codec = getString("track-list/\(i)/codec").uppercased()
            if selected && !codec.isEmpty {
                if type == "video" { videoCodec = codec == "H264" ? "H.264" : codec }
                if type == "audio" { audioCodec = codec }
            }
            guard type == "audio" || type == "sub" else { continue }
            let id = getString("track-list/\(i)/id")
            guard !id.isEmpty else { continue }

            let rawTitle = getString("track-list/\(i)/title")
            let lang = getString("track-list/\(i)/lang")

            let displayTitle = formatTrackTitle(title: rawTitle, lang: lang, codec: codec, fallbackIndex: i + 1)
            let track = MediaTrack(
                id: id,
                title: displayTitle,
                languageCode: lang.isEmpty ? nil : lang,
                isSelected: selected,
                isSubtitle: type == "sub"
            )
            if type == "audio" {
                audios.append(track)
            } else {
                subs.append(track)
            }
        }

        audioTracks = audios
        subtitleTracks = subs
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec

        // If Matroska per-track A/V metadata reports a true duration meaningfully shorter than a
        // subtitle-inflated container duration (e.g. 23:40 A/V vs 47:16 container), publish it at load
        // so 50% preload, 85% progress, and scrubber length all use the real episode duration.
        if maxAVTrackDuration > 1.0, duration > 0, maxAVTrackDuration < duration * 0.95 {
            effectiveAudioVideoDuration = maxAVTrackDuration
        }
    }

    /// Parses Matroska/FFmpeg track `DURATION` tags (`HH:MM:SS.fffffffff` or plain seconds).
    static func parseMatroskaDuration(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let plain = Double(trimmed), plain.isFinite, plain > 0 { return plain }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total.isFinite && total > 0 ? total : nil
    }

    private func formatTrackTitle(title: String, lang: String, codec: String, fallbackIndex: Int) -> String {
        let langName: String? = lang.isEmpty
            ? nil
            : Locale.current.localizedString(forLanguageCode: lang)?.localizedCapitalized ?? lang.uppercased()

        var parts: [String] = []
        if !title.isEmpty {
            parts.append(title)
            if let langName, !title.localizedCaseInsensitiveContains(langName) {
                parts.append(langName)
            }
        } else if let langName {
            parts.append(langName)
        } else {
            parts.append("Track \(fallbackIndex)")
        }

        if !codec.isEmpty {
            let prettyCodec = codec
                .replacingOccurrences(of: "SUBRIP", with: "SRT")
                .replacingOccurrences(of: "HDMV_PGS_SUBTITLE", with: "PGS")
                .replacingOccurrences(of: "EAC3", with: "Dolby Digital+")
                .replacingOccurrences(of: "AC3", with: "Dolby Digital")
            parts.append(prettyCodec)
        }
        return parts.joined(separator: " · ")
    }

    private func updateVideoMetadata() {
        if videoWidth > 0 && videoHeight > 0 {
            videoDimensions = "\(videoWidth)×\(videoHeight)"
        }
        guard videoWidth > 0, videoHeight > 0, containerFPS > 1.0 else { return }

        var extensions: [CFString: Any] = [:]
        switch videoPrimaries.lowercased() {
        case "bt.2020":
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        case "display-p3", "dci-p3":
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_P3_D65
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        default:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }

        switch videoGamma.lowercased() {
        case "pq", "smpte-st-2084":
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case "hlg", "arib-std-b67":
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        default:
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        }

        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: Int32(videoWidth),
            height: Int32(videoHeight),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDesc
        )
        if status == noErr, let formatDesc {
            preferredDisplayCriteria = DisplayCriteria(
                refreshRate: Float(containerFPS),
                formatDescription: formatDesc
            )
        }
    }

    // MARK: - libmpv C Helpers

    private func setOption(_ handle: OpaquePointer, _ key: String, _ value: String) {
        _ = mpv_set_option_string(handle, key, value)
    }

    private func runCommand(_ args: [String]) {
        guard let mpv else { return }
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }
        _ = cArgs.withUnsafeMutableBufferPointer { buf in
            buf.baseAddress?.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
                mpv_command(mpv, $0)
            }
        }
    }

    private func getString(_ name: String) -> String {
        guard let mpv, let cStr = mpv_get_property_string(mpv, name) else { return "" }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private func getDouble(_ name: String) -> Double {
        guard let mpv else { return .nan }
        var val = Double.nan
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &val)
        return val
    }

    private func getInt64(_ name: String) -> Int64 {
        guard let mpv else { return 0 }
        var val: Int64 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_INT64, &val)
        return val
    }

    private func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var val: Int32 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &val)
        return val != 0
    }
}
