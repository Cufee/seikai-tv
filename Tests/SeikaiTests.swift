#if os(tvOS)
import AVFAudio
#endif
import Observation
import Synchronization
import Foundation
import XCTest
@testable import Seikai

final class SeikaiTests: XCTestCase {

    func testRemoteInputRouterOverlaysAndCECMappings() {
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .upNextVisible), .dismissUpNext)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .skipPillVisible), .dismissSkipInterval)

        // Select behavior adapts by active overlay
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .skipPillVisible), .triggerSkipInterval)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .upNextVisible), .playNextEpisode(confirmToastFirst: false))
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .scrubbing), .commitScrub)

        // CEC / IR universal remote keys
        XCTAssertEqual(RemoteInputRouter.route(command: .channelUp, mode: .immersive), .playNextEpisode(confirmToastFirst: true))
        XCTAssertEqual(RemoteInputRouter.route(command: .channelDown, mode: .immersive), .playPreviousOrRestart(confirmToastFirst: true))
        XCTAssertEqual(RemoteInputRouter.route(command: .channelUp, mode: .immersive, channelChangesEpisode: false), .none)
        XCTAssertEqual(RemoteInputRouter.route(command: .nextEpisode, mode: .immersive), .playNextEpisode(confirmToastFirst: false))
        XCTAssertEqual(RemoteInputRouter.route(command: .stop, mode: .immersive), .exitPlayer)
        XCTAssertEqual(RemoteInputRouter.route(command: .openEpisodeNumberPad, mode: .immersive), .openEpisodeNumberPad)
        XCTAssertEqual(RemoteInputRouter.route(command: .openColorQuickSheet, mode: .immersive), .openColorQuickSheet)
    }

    // MARK: - Auto-Next State Machine

    func testUpNextDistinguishesHeldCountdownFromPauseAndAdvancesOnceAtEOF() {
        var ctrl = AutoNextController()
        var now: TimeInterval = 0
        func update(_ time: Double, duration: Double = 100, paused: Bool = false, held: Bool = false,
                    next: Bool = true, enabled: Bool = true) {
            ctrl.update(currentTime: time, duration: duration, isPaused: paused, eofReached: time == duration,
                        hasNextEpisode: next, autoPlayEnabled: enabled, isHeld: held, now: now)
        }
        update(91)
        XCTAssertEqual(ctrl.state, .idle)
        update(987, duration: 1000)
        XCTAssertEqual(ctrl.state, .idle)
        update(988, duration: 1000)
        XCTAssertEqual(ctrl.state, .idle)
        update(995, duration: 1000)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 5))
        update(995, duration: 1000, paused: true, held: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 5))
        update(995, duration: 1000, paused: true)
        XCTAssertEqual(ctrl.state, .idle)
        update(100, paused: true, next: false)
        XCTAssertEqual(ctrl.state, .idle)
        update(100, paused: true, enabled: false)
        XCTAssertEqual(ctrl.state, .offered)
        update(100, paused: true)
        now = 4
        update(100, paused: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 1))
        now = 5
        update(100, paused: true)
        XCTAssertEqual(ctrl.state, .advancing)
        update(100, paused: true)
        XCTAssertEqual(ctrl.state, .advancing)

        XCTAssertTrue(ctrl.cancelIfInterrupted(.seekedPastEnd))
        XCTAssertEqual(ctrl.state, .idle)
        update(75)
        update(100, paused: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 5), "A fresh EOF can start Up Next after an aborted advance")
    }

    func testAutomaticNextWaitsForBothCreditsAndFiveUnheldSecondsAtEverySpeed() {
        for speed in [0.75, 1.0, 2.0] {
            var ctrl = AutoNextController()
            func update(_ time: Double, _ now: Double, held: Bool = false) {
                ctrl.update(currentTime: time, duration: 1440, isPaused: held, eofReached: false,
                            hasNextEpisode: true, autoPlayEnabled: true, isHeld: held,
                            creditsStart: 1350, autoSkipEnabled: true, playbackRate: speed, now: now)
            }
            update(1350 - speed * 5.1, 0)
            XCTAssertEqual(ctrl.state, .idle)
            update(1350 - speed * 5, 1)
            XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 5))
            update(1350 - speed * 4, 2)
            update(1350 - speed * 4, 3, held: true)
            update(1350 - speed * 4, 30)
            XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 4))
            update(1349.95, 34)
            XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 1))
            update(1350, 34.1)
            XCTAssertEqual(ctrl.state, .advancing)
            ctrl.resetForNewEpisode()
            update(1349, 40)
            update(1350, 41)
            XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 4))
            ctrl.dismiss()
            update(1360, 51)
            XCTAssertEqual(ctrl.state, .dismissed)
        }
    }

    func testRefinedDurationDoesNotRestartAnEndCountdown() {
        var ctrl = AutoNextController()
        ctrl.update(currentTime: 1435, duration: 1440, isPaused: false, eofReached: false,
                    hasNextEpisode: true, autoPlayEnabled: true, now: 0)
        ctrl.update(currentTime: 1438, duration: 1439.98, isPaused: false, eofReached: false,
                    hasNextEpisode: true, autoPlayEnabled: true, now: 3)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 2))
        ctrl.update(currentTime: 1439.98, duration: 1439.98, isPaused: true, eofReached: true,
                    hasNextEpisode: true, autoPlayEnabled: true, now: 5)
        XCTAssertEqual(ctrl.state, .advancing)
    }

    func testShortCreditsCanAutoSkipBeforeOfferingManualPlayNext() {
        var ctrl = AutoNextController()
        for time in [1430.0, 1432.0, 1440.0] {
            let ended = time == 1440
            ctrl.update(currentTime: time, duration: 1440, isPaused: ended, eofReached: ended,
                        hasNextEpisode: true, autoPlayEnabled: false, creditsStart: 1432,
                        autoSkipEnabled: true, playbackRate: 2)
            XCTAssertEqual(ctrl.state, ended ? .offered : .idle)
        }
    }

    func testManualOfferAndAutoplayAreIndependentOfSkipping() {
        for autoplay in [false, true] {
            var ctrl = AutoNextController()
            func update(_ time: Double, _ now: Double, finished: Bool = false) {
                ctrl.update(currentTime: time, duration: 1440, isPaused: finished, eofReached: finished,
                            hasNextEpisode: true, autoPlayEnabled: autoplay, creditsStart: 1350, now: now)
            }
            update(1349, 0)
            XCTAssertEqual(ctrl.state, .idle)
            update(1350, 1)
            XCTAssertEqual(ctrl.state, .offered)
            update(1435, 86)
            XCTAssertEqual(ctrl.state, autoplay ? .countdown(secondsRemaining: 5) : .offered)
            update(1440, 92)
            XCTAssertEqual(ctrl.state, autoplay ? .countdown(secondsRemaining: 1) : .offered)
            update(1440, 93, finished: true)
            XCTAssertEqual(ctrl.state, autoplay ? .advancing : .offered)
        }
    }

    func testInflatedSubtitleDurationAutoplayAndEndReasonDiscrimination() {
        for reason in [PlaybackEndReason.verifiedAudioVideoEnd, .networkInterruption, .userStopped, .seekedPastEnd] {
            let natural = reason == .verifiedAudioVideoEnd
            // A genuine end counts even at 50% of a padded file. Other ends don't count even at 100%.
            let duration = natural ? 2836.24 : 1420
            var autoNext = AutoNextController()
            autoNext.update(currentTime: 1420, duration: duration, isPaused: true, eofReached: true,
                            hasNextEpisode: true, autoPlayEnabled: true, endReason: reason)
            XCTAssertEqual(autoNext.state, natural ? .countdown(secondsRemaining: 5) : .idle, "\(reason)")

            var continuity = ContinuityController()
            XCTAssertTrue(continuity.shouldSave(currentTime: 1000, duration: duration, nowWallTime: 10))
            XCTAssertEqual(continuity.shouldSave(currentTime: 1420, duration: duration, nowWallTime: 11,
                                                 endReason: reason), natural, "\(reason)")
        }
    }

    // MARK: - Continuity & Progress Thresholds

    func testContinuityPeriodicSync85PercentCompletionAndResumeWindow() {
        var ctrl = ContinuityController()

        func resume(_ seconds: Double) -> Double {
            ctrl.recommendedResumeTime(from: ContinuityWatchHistoryItem(mediaId: 1, episodeNumber: 1,
                filepath: nil, currentTime: seconds, duration: 100, kind: nil, timeUpdated: nil))
        }
        XCTAssertEqual(resume(5), 0)
        XCTAssertEqual(resume(89), 89)
        XCTAssertEqual(resume(90), 0)
        XCTAssertTrue(ctrl.shouldSave(currentTime: 2, duration: 100, nowWallTime: 1000))
        XCTAssertFalse(ctrl.shouldSave(currentTime: 16, duration: 100, nowWallTime: 1014))
        XCTAssertTrue(ctrl.shouldSave(currentTime: 17, duration: 100, nowWallTime: 1015))
        XCTAssertFalse(ctrl.shouldSave(currentTime: 84, duration: 100, nowWallTime: 1019))
        XCTAssertTrue(ctrl.shouldSave(currentTime: 85, duration: 100, nowWallTime: 1020))
        XCTAssertFalse(ctrl.shouldSave(currentTime: 90, duration: 100, nowWallTime: 1025))
        XCTAssertTrue(ctrl.shouldSave(currentTime: 95, duration: 100, nowWallTime: 1030))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private func fixtureClip(_ ext: String = "mp4") throws -> URL {
        guard let folder = ProcessInfo.processInfo.environment["SEIKAI_FIXTURES"] else {
            throw XCTSkip("Run Scripts/test_release.sh to generate playback clips")
        }
        let file = URL(filePath: folder).appending(path: "end.\(ext)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        return file
    }

    @MainActor
    func testAWaitIsOnlyShownOnceItHasLastedAndThenDoesNotBlink() async throws {
        let reveal = DelayedReveal(delay: 0.05, minimumVisible: 0.2)

        // A quick start: over before the delay, so nothing is ever shown.
        reveal.update(waiting: true)
        XCTAssertFalse(reveal.isVisible)
        reveal.update(waiting: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(reveal.isVisible, "A wait shorter than the delay must not flash an indicator afterwards")

        // A real wait is shown; ending right after, it stays long enough to be seen, then goes.
        reveal.update(waiting: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while !reveal.isVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(reveal.isVisible)
        reveal.update(waiting: false)
        XCTAssertTrue(reveal.isVisible, "Once shown it stays for its minimum time")
        // Stalling again inside that time keeps it up without a gap.
        reveal.update(waiting: true)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(reveal.isVisible)
        reveal.update(waiting: false)
        XCTAssertFalse(reveal.isVisible, "Shown for longer than its minimum, it goes as soon as the wait ends")
    }

    @MainActor
    func testPlayerIsLoadingUntilTheFirstFrameAndBackCancelsThroughout() async throws {
        let streamURL = try fixtureClip()
        let app = AppState()
        let model = PlayerUIModel(session: SeikaiPlayerSession(app: app))
        model.waitingChanged()

        // Resolving the stream: nothing has played, so the loading screen is up at once, without status.
        app.isStartingStream = true
        XCTAssertEqual(model.mode, .loading)
        XCTAssertTrue(model.showsLoadingScreen)
        XCTAssertFalse(model.loadingReveal.isVisible, "Status waits for the start to take a noticeable time")
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: model.mode), .cancelLoading)

        // The address is known and the engine is opening it: still loading, Back still cancels.
        app.activeItem = PlaybackItem(
            id: "5", mediaId: 1, animeTitle: "Northern Skies", episodeNumber: 5,
            episodeTitle: "Winter Signal", url: streamURL, headers: [:], resumeTime: 0
        )
        app.isStartingStream = false
        app.engine.load(url: streamURL, headers: [:], startTime: 0)
        defer { app.engine.stop() }
        XCTAssertTrue(app.engine.isAwaitingFirstFrame)
        XCTAssertEqual(model.mode, .loading, "Loading lasts until the first frame, not until the address is known")
        XCTAssertEqual(model.loadingStatus.title, "Opening video")
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: model.mode), .cancelLoading)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: model.mode), .none)

        for _ in 0..<100 where app.engine.isAwaitingFirstFrame {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(app.engine.isAwaitingFirstFrame, "Fixture stream should reach its first frame")
        XCTAssertNotEqual(model.mode, .loading)
        model.waitingChanged()
        XCTAssertFalse(model.showsLoadingScreen)
        XCTAssertFalse(model.loadingReveal.isVisible, "A start this quick never showed a loading status")
        XCTAssertFalse(model.isStalled)

        // Between episodes the picture stays up; the loading screen only comes in if the wait drags on.
        app.isStartingStream = true
        model.waitingChanged()
        XCTAssertEqual(model.mode, .loading)
        XCTAssertFalse(model.showsLoadingScreen, "The last frame stays while a quick episode change resolves")
        try await Task.sleep(for: .seconds(PlayerUIModel.waitRevealSeconds + 0.3))
        XCTAssertTrue(model.showsLoadingScreen)
        XCTAssertTrue(model.loadingReveal.isVisible)
    }

    func testMetadataLineFormatsYearsWithoutGroupingAndScoresOutOfTen() throws {
        let anime = try decode(
            BaseAnime.self,
            #"{"id":154587,"format":"TV","seasonYear":2023,"episodes":28,"meanScore":90,"status":"FINISHED"}"#
        )
        XCTAssertEqual(Format.metadata(for: anime), ["TV", "2023", "28 episodes", "★ 9.0"])
        XCTAssertEqual(TVFormat.timecode(3725), "1:02:05")
        XCTAssertEqual(TVFormat.timecode(65), "1:05")
    }

    func testAnEpisodeThatEndsAfterUpNextWasDismissedIsNotAutoAdvanced() {
        var controller = AutoNextController()
        controller.update(currentTime: 1435, duration: 1440, isPaused: false, eofReached: false,
                          hasNextEpisode: true, autoPlayEnabled: true)
        guard case .countdown = controller.state else { return XCTFail("Countdown should start near the end") }

        controller.dismiss()
        controller.update(currentTime: 1440, duration: 1440, isPaused: true, eofReached: true,
                          hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertEqual(controller.state, .dismissed)
    }

    func testSkippingBackDuringUpNextStopsItUntilTheRealEnd() {
        for start in [1440.0, 1439.8] {
            var controller = AutoNextController()
            func tick(_ time: Double) {
                controller.update(currentTime: time, duration: 1440, isPaused: time == 1440, eofReached: time == 1440,
                                  hasNextEpisode: true, autoPlayEnabled: true)
            }
            tick(start)
            guard case .countdown = controller.state else { return XCTFail("No countdown at \(start)") }
            controller.rewound()
            XCTAssertEqual(controller.state, .idle)
            // EOF can already be set or arrive while the player coalesces the skip.
            if start < 1440 { tick(1439.9) }
            tick(1440)
            XCTAssertEqual(controller.state, .idle)
            controller.seekSent()
            if start == 1440 { tick(1440) } // A stale EOF may outlive the seek command.
            XCTAssertEqual(controller.state, .idle)
            tick(1430)
            tick(1432)
            XCTAssertEqual(controller.state, .idle)
            tick(1440)
            guard case .countdown = controller.state else { return XCTFail("Up Next should return at the real end") }
        }
    }

    /// An end with no playback behind it is a failed start unless the playhead is at the known A/V end.
    /// Neither the time since load nor a share of the container duration verifies a finish.
    func testEndWithoutPlaybackIsAFailedStart() {
        // Cold: a resume to 60 s of a 1421 s episode ends at 0:00 at once.
        XCTAssertTrue(MPVPlaybackEngine.isFailedStart(position: 0, playedSeconds: 0, knownEnd: 1421.4))
        // Slow or late: a stalled start that ends at 86% without ever advancing.
        XCTAssertTrue(MPVPlaybackEngine.isFailedStart(position: 1222, playedSeconds: 0, knownEnd: 1421.4))
        // Unknown duration and nothing played.
        XCTAssertTrue(MPVPlaybackEngine.isFailedStart(position: 0, playedSeconds: 0.4, knownEnd: nil))
        // Padded MKV resumed at 117.5: real end at the A/V length (120.16) of a 240 s container.
        XCTAssertFalse(MPVPlaybackEngine.isFailedStart(position: 120.1, playedSeconds: 2.6, knownEnd: 120.16))
        XCTAssertFalse(MPVPlaybackEngine.isFailedStart(position: 120.1, playedSeconds: 0, knownEnd: 120.16))
        // Same, with only the inflated container length known: it played, so it's a real end.
        XCTAssertFalse(MPVPlaybackEngine.isFailedStart(position: 120.1, playedSeconds: 2.6, knownEnd: 240))
        // A short clip of unknown length that played to its end.
        XCTAssertFalse(MPVPlaybackEngine.isFailedStart(position: 3.2, playedSeconds: 3.1, knownEnd: nil))
    }

    #if os(tvOS)
    @MainActor
    func testDisconnectDuringLoadStaysPausedUntilPlay() async throws {
        let clip = try fixtureClip()
        let mpv = MPVPlaybackEngine()
        defer { mpv.shutdown() }
        for engine: any PlaybackEngine in [mpv, AVPlayerPlaybackEngine()] {
            defer { engine.stop() }
            engine.load(url: clip, headers: [:], startTime: 0)
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(), userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                ])
            // An active scene callback can arrive before the file is ready.
            engine.setBackgrounded(false)
            let loaded = Date().addingTimeInterval(10)
            while engine.duration <= 0, Date() < loaded { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThan(engine.duration, 0, engine.engineName)
            try await Task.sleep(for: .seconds(1))
            XCTAssertTrue(engine.isPaused, engine.engineName)
            XCTAssertLessThan(engine.currentTime, 0.5, engine.engineName)

            let startPaused = engine.pauseRequested
            engine.stop()
            XCTAssertFalse(engine.pauseRequested)
            engine.load(url: clip, headers: [:], startTime: 0, length: nil, etag: nil, startPaused: startPaused)
            engine.setBackgrounded(false)
            let replaced = Date().addingTimeInterval(10)
            while engine.status == .loading, Date() < replaced { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(engine.status, .paused, engine.engineName)
            XCTAssertTrue(engine.pauseRequested, engine.engineName)
            engine.play()
            XCTAssertFalse(engine.pauseRequested)
            let playing = Date().addingTimeInterval(6)
            while engine.currentTime < 1, Date() < playing { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThanOrEqual(engine.currentTime, 1, engine.engineName)
            engine.pause()
            engine.seekForSkip(to: engine.displayDuration)
            XCTAssertTrue(engine.pauseRequested, "Skip Ending must not turn a pause into Play")
        }
    }
    #endif

    /// A stream that finishes loading while Seikai is in the background must not start sound: with the
    /// audio route given back, sound from a backgrounded app is what stalled every app on the Apple TV.
    @MainActor
    func testAStreamLoadedInTheBackgroundWaitsPausedForPlay() async throws {
        let clip = try fixtureClip("mkv")
        let engine = MPVPlaybackEngine()
        defer { engine.shutdown() }

        engine.setBackgrounded(true)
        engine.load(url: clip, headers: [:], startTime: 10)
        let loaded = Date().addingTimeInterval(10)
        while engine.duration <= 0, Date() < loaded { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(engine.duration, 0, "The file loads")
        engine.play()
        try? await Task.sleep(for: .seconds(2))
        XCTAssertTrue(engine.isPaused, "It waits paused, and Play does nothing while in the background")
        XCTAssertLessThan(engine.currentTime, 10.5, "Nothing played")

        engine.setBackgrounded(false)
        engine.play()
        let playing = Date().addingTimeInterval(6)
        while engine.currentTime < 11, Date() < playing { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThanOrEqual(engine.currentTime, 11, "Back in front, Play plays")

        // Back in front before the file arrived: the viewer is watching it load, so it starts by itself.
        engine.setBackgrounded(true)
        engine.load(url: clip, headers: [:], startTime: 20)
        engine.setBackgrounded(false)
        let started = Date().addingTimeInterval(8)
        while engine.currentTime < 21, Date() < started { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThanOrEqual(engine.currentTime, 21, "A load that finishes after the return plays")
        XCTAssertFalse(engine.isPaused)

        #if os(tvOS) && targetEnvironment(simulator)
        engine.load(url: clip, headers: [:], startTime: 30)
        engine.setBackgrounded(true)
        RecordingProtocol.disconnectHeadphones()
        engine.setBackgrounded(false)
        XCTAssertTrue(engine.pauseRequested, "Returning before FILE_LOADED must respect a disconnect while away")
        XCTAssertTrue(engine.isPaused)
        #endif
    }

    @MainActor
    func testMPVSubtitleInflatedMKVEndsWithAudioAndVideo() async throws {
        let engine = MPVPlaybackEngine()
        defer { engine.shutdown() }

        // The ASS event lasts twice as long as the audio and video tracks.
        engine.load(url: try fixtureClip("mkv"), headers: [:], startTime: 117.5)
        var detectedAVDurationBeforeEOF: Double?
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !engine.eofReached, let avDur = engine.effectiveAudioVideoDuration, detectedAVDurationBeforeEOF == nil {
                detectedAVDurationBeforeEOF = avDur
            }
            if engine.eofReached { break }
            try? await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertNotNil(detectedAVDurationBeforeEOF, "True A/V duration should be read from Matroska track-list/N/metadata/DURATION before EOF")
        if let avDur = detectedAVDurationBeforeEOF {
            XCTAssertEqual(avDur, 120.16, accuracy: 0.5, "Track metadata A/V duration should match ~120.16s (not inflated 240s)")
        }
        XCTAssertTrue(engine.eofReached, "Subtitle-inflated MKV should reach verified EOF at real A/V end (~120s)")
        XCTAssertEqual(engine.endReason, .verifiedAudioVideoEnd)
        XCTAssertGreaterThan(engine.duration, 200, "Container duration should be inflated (~240s)")
        XCTAssertEqual(engine.displayDuration, 120.16, accuracy: 0.5, "The timeline, Up Next and progress use A/V length")
        XCTAssertLessThan(engine.currentTime, 130, "Verified EOF should happen at true A/V end (~120s), not container end")
        XCTAssertNotNil(engine.effectiveAudioVideoDuration, "Engine should record effective A/V duration when EOF precedes inflated container duration")
        XCTAssertFalse(engine.audioTracks.isEmpty, "MKV should enumerate audio tracks")
        XCTAssertFalse(engine.subtitleTracks.isEmpty, "MKV should enumerate ASS subtitle tracks")
    }

    @MainActor
    func testUnpauseHidesHUDQuicklyWhileShowHUDKeepsFullIdleDelay() async throws {
        let streamURL = try fixtureClip()
        let app = AppState()
        app.activeItem = PlaybackItem(
            id: "5", mediaId: 1, animeTitle: "Northern Skies", episodeNumber: 5,
            episodeTitle: "Winter Signal", url: streamURL, headers: [:], resumeTime: 0
        )
        app.engine.load(url: streamURL, headers: [:], startTime: 0)
        defer { app.engine.stop() }
        // The player takes no transport commands until the first frame is up.
        for _ in 0..<100 where app.engine.isPaused || app.engine.isAwaitingFirstFrame {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(app.engine.isPaused, "Fixture stream should start playing")
        XCTAssertFalse(app.engine.isAwaitingFirstFrame, "Fixture stream should reach its first frame")

        let model = PlayerUIModel(session: SeikaiPlayerSession(app: app))

        // Showing the HUD while playing keeps the full idle delay (4 s).
        model.handle(.showHUD)
        XCTAssertTrue(model.hudVisible)
        try? await Task.sleep(for: .milliseconds(1100))
        XCTAssertTrue(model.hudVisible, "Show HUD should stay visible longer than the quick unpause hide")

        // Pausing then unpausing via Select on the scrubber hides the HUD quickly (hudResumeHideSeconds = 0.75 s).
        model.scrubberSelected()
        XCTAssertTrue(app.engine.isPaused)
        XCTAssertTrue(model.hudVisible)

        model.scrubberSelected()
        XCTAssertFalse(app.engine.isPaused)
        try? await Task.sleep(for: .milliseconds(1100))
        XCTAssertFalse(model.hudVisible, "Unpausing should hide player controls quickly")
    }

    // MARK: - Change Source & Bounded Stall Recovery

    func testStallRecoveryControllerDistinguishesBriefBufferingPauseSeekAndManualChoice() {
        var ctrl = StallRecoveryController()
        func tick(_ time: TimeInterval, percent: Int = 0, paused: Bool = false, scrubbing: Bool = false,
                  seeking: Bool = false, pickerOpen: Bool = false) -> StallRecoveryController.Action {
            ctrl.evaluate(now: time, status: .buffering, isPaused: paused, isScrubbing: scrubbing,
                          isSeeking: seeking, eofReached: false, bufferingPercent: percent,
                          supportsSourceSwitching: !pickerOpen)
        }
        XCTAssertEqual(tick(0), .none)
        XCTAssertEqual(tick(17), .none)
        XCTAssertEqual(tick(18, percent: 10), .none, "A rising buffer resets the clock")
        XCTAssertEqual(tick(35, percent: 10), .none)
        XCTAssertEqual(tick(40, paused: true), .none)
        XCTAssertEqual(tick(60), .none)
        XCTAssertEqual(tick(80, scrubbing: true), .none)
        XCTAssertEqual(tick(100), .none)
        XCTAssertEqual(tick(120, pickerOpen: true), .none)
        XCTAssertEqual(tick(140), .none)
        XCTAssertEqual(tick(155, seeking: true), .none)
        XCTAssertEqual(tick(172, seeking: true), .none)
        XCTAssertEqual(tick(173), .retryCurrentSource, "Only a new seek gets another 18 seconds")
        XCTAssertEqual(tick(200), .none, "Retry still in flight")
        ctrl.finishRecoveryAttempt()
        XCTAssertEqual(tick(210), .none)
        XCTAssertEqual(tick(228), .switchToAlternativeSource)
        ctrl.finishRecoveryAttempt()
        XCTAssertFalse(ctrl.tryAlternative(), "Failed starts share the same switch limit as stalls")
        XCTAssertEqual(tick(240), .none)
        XCTAssertEqual(tick(258), .surfaceManualSourcePicker)
        XCTAssertTrue(ctrl.isExhausted)
        XCTAssertEqual(tick(280), .none)

        ctrl.recordManualSelection()
        XCTAssertFalse(ctrl.isExhausted)
        XCTAssertFalse(ctrl.tryAlternative(), "Never override a manual release after a failed start")
        XCTAssertEqual(tick(300), .none)
        XCTAssertEqual(tick(318), .retryCurrentSource)
        ctrl.finishRecoveryAttempt()
        XCTAssertEqual(tick(330), .none)
        XCTAssertEqual(tick(348), .surfaceManualSourcePicker)
    }

    func testOpeningOnlySwitchesAfterSilenceAndNeverOverridesAManualChoice() {
        var ctrl = StallRecoveryController()
        func tick(_ time: Double, bytes: UInt64, paused: Bool = false, alternative: Bool = true) -> StallRecoveryController.Action {
            ctrl.evaluate(now: time, status: .loading, isPaused: paused, isScrubbing: false,
                          isSeeking: false, eofReached: false, bufferingPercent: nil,
                          supportsSourceSwitching: true, openingBytes: bytes, hasAlternative: alternative)
        }
        XCTAssertEqual(tick(0, bytes: 0), .none)
        XCTAssertEqual(tick(7, bytes: 32), .none)
        XCTAssertEqual(tick(14, bytes: 1024), .none)
        XCTAssertEqual(tick(21, bytes: 1024, paused: true), .none)
        XCTAssertEqual(tick(35, bytes: 1024), .none)
        XCTAssertEqual(tick(42, bytes: 1024), .none)
        XCTAssertEqual(tick(43, bytes: 1024), .switchToAlternativeSource)
        XCTAssertEqual(tick(63, bytes: 1024), .none)
        ctrl.finishRecoveryAttempt()
        XCTAssertEqual(tick(70, bytes: 0), .none)
        XCTAssertEqual(tick(88, bytes: 0), .surfaceManualSourcePicker)
        ctrl.recordManualSelection()
        XCTAssertEqual(tick(90, bytes: 0), .none)
        XCTAssertEqual(tick(98, bytes: 0), .none)
        XCTAssertEqual(tick(108, bytes: 0), .surfaceManualSourcePicker)
        ctrl = StallRecoveryController()
        XCTAssertEqual(tick(120, bytes: 0, alternative: false), .none)
        XCTAssertEqual(tick(128, bytes: 0, alternative: false), .none)
        XCTAssertEqual(tick(138, bytes: 0, alternative: false), .surfaceManualSourcePicker)
    }

    func testResumeSeekStillUsesOpeningRecoveryBeforeFirstFrame() {
        var ctrl = StallRecoveryController()
        func tick(_ time: Double, _ bytes: UInt64?, alternative: Bool = true) -> StallRecoveryController.Action {
            ctrl.evaluate(now: time, status: bytes == nil ? .buffering : .loading,
                          isPaused: false, isScrubbing: false, isSeeking: true, eofReached: false,
                          bufferingPercent: nil, supportsSourceSwitching: true,
                          openingBytes: bytes, hasAlternative: alternative)
        }
        XCTAssertEqual(tick(0, 0), .none)
        XCTAssertEqual(tick(7, 65536), .none)
        XCTAssertEqual(tick(14, 65536), .none)
        XCTAssertEqual(tick(15, 65536), .switchToAlternativeSource)
        ctrl.finishRecoveryAttempt()
        XCTAssertEqual(tick(16, 0), .none)
        XCTAssertEqual(tick(34, 0), .surfaceManualSourcePicker)
        ctrl.recordManualSelection()
        XCTAssertEqual(tick(40, 0), .none)
        XCTAssertEqual(tick(48, 0), .none)
        XCTAssertEqual(tick(58, 0), .surfaceManualSourcePicker)
        ctrl = StallRecoveryController()
        XCTAssertEqual(tick(60, nil), .none)
        XCTAssertEqual(tick(68, nil), .none)
        XCTAssertEqual(tick(78, nil), .retryCurrentSource)
    }

    func testRemoteInputRouterChangeSourcePromptAndBackSafety() {
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .loading, changeSourcePromptActive: false), .none)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .loading, changeSourcePromptActive: true), .openSourcesPanel)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .loading, changeSourcePromptActive: true), .cancelLoading)

        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .immersive, changeSourcePromptActive: false), .togglePlayPause)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .immersive, changeSourcePromptActive: true), .openSourcesPanel)
        XCTAssertEqual(RemoteInputRouter.route(command: .playPause, mode: .immersive, changeSourcePromptActive: true), .togglePlayPause)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .immersive, changeSourcePromptActive: true), .exitPlayer)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .panelOpen, changeSourcePromptActive: true), .closePanel)
    }

    @MainActor
    func testNextEpisodeSkipsUnairedEpisodes() throws {
        func episode(_ n: Int) throws -> AnimeEpisode {
            try decode(AnimeEpisode.self, #"{"episodeNumber":\#(n),"progressNumber":\#(n),"aniDBEpisode":"\#(n)","displayTitle":"E\#(n)"}"#)
        }
        let app = AppState()
        app.activeEpisodeQueue = [try episode(5), try episode(4), try episode(3)]
        func item(_ n: Int) -> PlaybackItem {
            PlaybackItem(
                id: "e\(n)", mediaId: 1, animeTitle: "Airing", episodeNumber: n,
                episodeTitle: "E\(n)", url: URL(string: "http://127.0.0.1/e\(n).mp4")!, headers: [:], resumeTime: 0
            )
        }
        app.activeItem = item(3)
        XCTAssertEqual(app.nextEpisodeInQueue?.episodeNumber, 4, "Queue order need not be chronological")
        app.activeItem = item(5)
        XCTAssertEqual(app.previousEpisodeInQueue?.episodeNumber, 4)
        app.activeItem = item(3)
        // Episode 5 airs next, so 4 is the last one out.
        app.activeAnime = try decode(BaseAnime.self, #"{"id": 1, "episodes": 12, "nextAiringEpisode": {"episode": 5}}"#)
        XCTAssertEqual(app.nextEpisodeInQueue?.episodeNumber, 4)
        app.activeItem = item(4)
        XCTAssertNil(app.nextEpisodeInQueue, "Episode 5 hasn't aired")
        // Once episode 5's airing time passes, it counts as aired even with this data.
        app.activeAnime = try decode(BaseAnime.self, #"{"id": 1, "episodes": 12, "nextAiringEpisode": {"episode": 5, "airingAt": \#(Int(Date.now.timeIntervalSince1970) - 60)}}"#)
        XCTAssertEqual(app.nextEpisodeInQueue?.episodeNumber, 5)
        // An old snapshot (E5 aired last week) doesn't hide a downloaded E6, nor admit a future E7.
        func downloaded(_ n: Int) throws -> AnimeEpisode {
            try decode(AnimeEpisode.self, #"{"episodeNumber":\#(n),"progressNumber":\#(n),"aniDBEpisode":"\#(n)","displayTitle":"E\#(n)","localFile":{"path":"/a/e\#(n).mkv","name":"e\#(n).mkv"}}"#)
        }
        app.activeEpisodeQueue = [try episode(5), try downloaded(6), try episode(7)]
        app.activeAnime = try decode(BaseAnime.self, #"{"id": 1, "episodes": 12, "nextAiringEpisode": {"episode": 5, "airingAt": \#(Int(Date.now.timeIntervalSince1970) - 7 * 86_400)}}"#)
        app.activeItem = item(5)
        XCTAssertEqual(app.nextEpisodeInQueue?.episodeNumber, 6)
        app.activeItem = item(6)
        XCTAssertNil(app.nextEpisodeInQueue, "E7 is a future placeholder")
        // A show that hasn't started lists placeholders: none is out, unless it's a downloaded file or
        // its scheduled first airing has passed.
        let upcoming = try decode(BaseAnime.self, #"{"id": 2, "status": "NOT_YET_RELEASED", "episodes": 12}"#)
        XCTAssertFalse(AppState.hasAired(try episode(1), of: upcoming))
        XCTAssertTrue(AppState.hasAired(try downloaded(1), of: upcoming))
        let premiered = try decode(BaseAnime.self, #"{"id": 2, "status": "NOT_YET_RELEASED", "episodes": 12, "nextAiringEpisode": {"episode": 1, "airingAt": \#(Int(Date.now.timeIntervalSince1970) - 60)}}"#)
        XCTAssertTrue(AppState.hasAired(try episode(1), of: premiered))
        XCTAssertFalse(AppState.hasAired(try episode(2), of: premiered))
        // A finished show offers every listed episode.
        app.activeAnime = try decode(BaseAnime.self, #"{"id": 1, "episodes": 12}"#)
        XCTAssertEqual(app.nextEpisodeInQueue?.episodeNumber, 7)
    }
}

@MainActor
final class SeikaiContractTests: XCTestCase {
    private let grant = DeviceGrant(deviceId: "tv1", token: "fixture", expiresAt: .distantFuture)

    private func client(revoked: @escaping @MainActor @Sendable (String) -> Void = { _ in }) -> SeikaiClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingProtocol.self]
        RecordingProtocol.requests.withLock { $0 = [] }
        RecordingProtocol.statuses.withLock { $0 = [] }
        RecordingProtocol.headers.withLock { $0 = [:] }
        RecordingProtocol.body.withLock { $0 = nil }
        return SeikaiClient(grant: grant, configuration: configuration, revoked: revoked)
    }

    func testScheduleCombinesUTCPagesAcrossLocalMidnightsAndReusesThem() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let fall = ScheduleDay(try Date("2026-11-01T12:00:00Z", strategy: .iso8601), calendar: calendar)
        XCTAssertEqual(fall.start, try Date("2026-11-01T07:00:00Z", strategy: .iso8601))
        XCTAssertEqual(fall.end, try Date("2026-11-02T08:00:00Z", strategy: .iso8601))
        let spring = ScheduleDay(try Date("2026-03-08T12:00:00Z", strategy: .iso8601), calendar: calendar)
        XCTAssertEqual(spring.end.timeIntervalSince(spring.start), 23 * 3600)
        let schedule = AiringSchedule(calendar: calendar)
        schedule.now = fall.start.addingTimeInterval(3600)
        XCTAssertEqual(schedule.days.count, 14)
        XCTAssertEqual(schedule.days[6], fall.start)
        calendar.timeZone = .gmt
        XCTAssertEqual(ScheduleDay(fall.start, calendar: calendar).utcDates, ["2026-11-01"])

        let api = client()
        let card = #"{"id":"7","title":"Seven","year":2026,"format":"TV","status":"RELEASING","score":84}"#
        let start = Int(fall.start.timeIntervalSince1970), end = Int(fall.end.timeIntervalSince1970)
        // Both responses deliberately overlap. Keep distinct episodes of the same show exactly once.
        let json = """
        {"items":[{"show":\(card),"episode":1,"airingAt":\(start - 1)},
                  {"show":\(card),"episode":2,"airingAt":\(start)},
                  {"show":\(card),"episode":3,"airingAt":\(start + 3600)},
                  {"show":\(card),"episode":4,"airingAt":\(start + 7200)},
                  {"show":\(card),"episode":5,"airingAt":\(end - 1)},
                  {"show":\(card),"episode":6,"airingAt":\(end)}],"stale":false,"asOf":"2026-11-01T00:00:00Z"}
        """
        RecordingProtocol.statuses.withLock { $0 = [200, 200] }
        RecordingProtocol.body.withLock { $0 = Data(json.utf8) }
        await schedule.load(fall, using: api)
        await schedule.load(schedule.today, using: api)
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.compactMap { $0.url?.path() }.sorted(), ["/v1/schedule", "/v1/schedule"])
        XCTAssertEqual(requests.compactMap { $0.url?.query() }.sorted(), ["date=2026-11-01", "date=2026-11-02"])
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" })
        let items = fall.airings(in: schedule.pages)
        XCTAssertEqual(items.map(\.episode), [2, 3, 4, 5])
        XCTAssertEqual(items.map(\.anime.id), [7, 7, 7, 7])
        XCTAssertEqual(schedule.airingToday.map(\.episode), [4, 5, 3, 2])
        XCTAssertEqual(items.last?.time, fall.end.addingTimeInterval(-1))
        XCTAssertEqual(schedule.pages["2026-11-01"]?.freshness?.stale, false)

        // A busy UTC page must not consume a second request or block a different date.
        RecordingProtocol.headers.withLock { $0 = ["Retry-After": "360"] }
        RecordingProtocol.statuses.withLock { $0 = [503, 200] }
        for _ in 0..<2 {
            do {
                _ = try await api.schedule(utcDate: "2026-11-03")
                XCTFail("Expected the cooldown to hold")
            } catch SeikaiClientError.httpError(503, _) {
            } catch SeikaiClientError.unavailable {}
        }
        _ = try await api.schedule(utcDate: "2026-11-04")
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 4)
    }

    func testContinueWatchingEditsUseOnlyTheViewersShowVisibilityEndpoint() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [204, 503, 204] }
        try await api.setContinueWatchingHidden(true, mediaId: 7)
        do {
            try await api.setContinueWatchingHidden(false, mediaId: 7)
            XCTFail("A failed Undo must be reported to the viewer")
        } catch SeikaiClientError.httpError(503, _) {}
        try await api.setContinueWatchingHidden(false, mediaId: 7)
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.compactMap(\.httpMethod), ["DELETE", "PUT", "PUT"])
        for request in requests {
            XCTAssertEqual(request.url, try SeikaiClient.resolve("/v1/me/continue-watching/7"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.httpBody, Data("{}".utf8))
        }
    }

    func testColdShowOpenRecoversHiddenRewatchWithoutAddingAShelfCard() async throws {
        let app = AppState(client: client())
        // One fixture for the two concurrent requests, independent of their arrival order.
        let json = """
        {"show":{"id":"7","title":"Seven","year":2026,"format":"TV","status":"RELEASING","score":84},
         "episodes":[{"id":"7:1","number":1,"title":"One"},{"id":"7:2","number":2,"title":"Two"}],
         "showId":"7","episodeCount":2,"episodeId":"7:2","action":"resume","progress":{
           "7:1":{"positionMs":99000,"durationMs":100000,"completed":true,"resumable":false},
           "7:2":{"positionMs":25000,"durationMs":100000,"completed":true,"resumable":true},
           "70:1":{"positionMs":50000,"durationMs":100000,"completed":true,"resumable":true}}}
        """
        RecordingProtocol.statuses.withLock { $0 = [200, 200] }
        RecordingProtocol.body.withLock { $0 = Data(json.utf8) }
        let (entry, episodes) = await app.loadAnimeEntry(mediaId: 7)
        let request = try XCTUnwrap(RecordingProtocol.requests.withLock { $0.first { $0.url?.path == "/v1/shows/7/viewer" } })
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(app.nextUpEpisode(mediaId: 7, entry: entry, episodes: episodes)?.episodeNumber, 2)
        XCTAssertEqual(app.resumePosition(mediaId: 7, episodeNumber: 2), 25)
        XCTAssertEqual(app.watchedFraction(mediaId: 7, episodeNumber: 2), 0.25)
        XCTAssertTrue(app.library.isCompleted(mediaId: 7, episodeNumber: 1))
        XCTAssertFalse(app.library.isCompleted(mediaId: 70, episodeNumber: 1))
        XCTAssertTrue(app.continueWatchingEpisodes.isEmpty)

        var refreshed = LibrarySnapshot.empty
        refreshed.retainHistory(from: app.library, read: 1)
        XCTAssertEqual(refreshed.continuity["7"]?.episodeNumber, 2)
        XCTAssertTrue(refreshed.isCompleted(mediaId: 7, episodeNumber: 2))
        XCTAssertTrue(refreshed.continueWatching.isEmpty)
    }

    func testDeviceTimingsExcludeIdentifiersAndIgnoreReportingFailures() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [204, 503] }
        await api.reportStartup(elapsed: 3100, media: 1200, resumed: true)
        await api.reportStartup(elapsed: 6000, media: nil, resumed: false)
        await api.reportStartup(elapsed: 300_001, media: nil, resumed: false)
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        for (i, request) in requests.enumerated() {
            XCTAssertEqual(request.url, try SeikaiClient.resolve("/v1/device-timings"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["elapsedMs"] as? Int, i == 0 ? 3100 : 6000)
            XCTAssertEqual(body["failed"] as? Bool, i == 1)
            XCTAssertEqual(Set(body.keys), i == 0 ? ["elapsedMs", "mediaMs", "resumed", "failed"] : ["elapsedMs", "failed"])
        }
    }

    func testShowPreviewFollowUpWaitsForFullEpisodeList() async throws {
        let api = client()
        let card = #"{"id":"7","title":"Seven","year":2025,"format":"TV","status":"FINISHED","score":84}"#
        let preview = #"{"show":\#(card),"episodes":[{"id":"7:1","number":1,"title":"Episode 1"}],"stale":true,"detailsPending":true}"#
        let full = #"{"show":\#(card),"episodes":[{"id":"7:1","number":1,"title":"Train"},{"id":"7:2","number":2,"title":"Home"}],"stale":false}"#
        RecordingProtocol.statuses.withLock { $0 = [200, 503, 202, 200] }
        RecordingProtocol.headers.withLock { $0 = ["Retry-After": "1"] }
        RecordingProtocol.body.withLock { $0 = Data(preview.utf8) }
        let (initial, first) = try await api.show(7)
        XCTAssertEqual(initial.freshness?.detailsPending, true)
        XCTAssertEqual(first.count, 1)
        RecordingProtocol.body.withLock { $0 = Data(full.utf8) }
        let (published, final) = try await api.show(7, waitForDetails: true)
        XCTAssertEqual(published.freshness?.detailsPending, false)
        XCTAssertEqual(final.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(final.first?.resolvedTitle, "Train")
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Prefer") }, [nil, "wait=4", "wait=4", "wait=4"])
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" })
    }

    // Optimized Swift once published all three concurrent responses under the same shelf ID.
    func testHomePublishesDistinctDiscoverShelvesWithoutLoadingOtherRows() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [200, 200, 200] }
        let page = #"{"items":[{"id":"7","title":"Seven","year":2026,"format":"TV","status":"RELEASING","score":84}],"page":1,"hasNext":false}"#
        RecordingProtocol.body.withLock { $0 = Data(page.utf8) }
        let catalog = DiscoveryCatalog()
        defer { catalog.reset() }
        catalog.load(using: api, homeOnly: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while !catalog.pending.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(catalog.pending.isEmpty)
        XCTAssertEqual(catalog.shelves.map(\.id), [.airing, .trending, .bestOfLastSeason])
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 3)
    }

    func testHomeRecoversWhenAnEmptyPageIsStillRefreshing() async throws {
        let api = client()
        let catalog = DiscoveryCatalog()
        defer { catalog.reset() }
        RecordingProtocol.statuses.withLock { $0 = Array(repeating: 200, count: 6) }
        RecordingProtocol.body.withLock {
            $0 = Data(#"{"items":[],"page":1,"hasNext":false,"stale":true}"#.utf8)
        }
        catalog.load(using: api, homeOnly: true)
        let deadline = ContinuousClock.now + .seconds(7)
        while !catalog.pending.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(catalog.failures.count, 3)
        RecordingProtocol.body.withLock {
            $0 = Data(#"{"items":[{"id":"7","title":"Seven","year":2026,"format":"TV","status":"RELEASING","score":84}],"page":1,"hasNext":false,"stale":false}"#.utf8)
        }
        while !catalog.failures.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(catalog.shelves.map(\.id), [.airing, .trending, .bestOfLastSeason])
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 6)
    }

    func testPartialEpisodeTitlesSurviveAFollowUp() throws {
        let show = try JSONDecoder().decode(BaseAnime.self, from: Data(#"{"id":7}"#.utf8))
        let partial = try JSONDecoder().decode(EpisodeTitles.self, from: Data(#"{"titles":{"7:1":"Train"},"retryAfter":3}"#.utf8))
        let next = try JSONDecoder().decode(EpisodeTitles.self, from: Data(#"{"titles":{"7:2":"Road"}}"#.utf8))
        XCTAssertEqual(partial.retryAfter, 3)
        XCTAssertNil(next.retryAfter)
        var titles = EpisodeTitles()
        titles.merge(partial)
        titles.merge(next)
        XCTAssertEqual(titles.label(for: AnimeEpisode(media: show, number: 1)), "E1 · Train")
        XCTAssertEqual(titles.label(for: AnimeEpisode(media: show, number: 2)), "E2 · Road")
    }

    func testOptionalEpisodeTitlesMatchFullIDsAndKeepCatalogNames() async throws {
        let api = client()
        let show = try JSONDecoder().decode(BaseAnime.self, from: Data(#"{"id":7}"#.utf8))
        RecordingProtocol.statuses.withLock { $0 = [200, 404] }
        RecordingProtocol.body.withLock {
            $0 = Data(#"{"titles":{"7:3":"Night Train","7:4":"  ","8:5":"Wrong show","7:6":"Episode 6"}}"#.utf8)
        }
        let titles = await api.episodeTitles(7)
        let request = try XCTUnwrap(RecordingProtocol.requests.withLock { $0.first })
        XCTAssertEqual(request.url, try SeikaiClient.resolve("/v1/shows/7/episode-titles"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let third = AnimeEpisode(media: show, number: 3, title: "Episode 3")
        XCTAssertEqual(titles.label(for: third), "E3 · Night Train")
        XCTAssertEqual(titles.label(for: AnimeEpisode(media: show, number: 3, title: "Dawn")), "E3 · Dawn")
        for number in 4...6 {
            XCTAssertEqual(titles.label(for: AnimeEpisode(media: show, number: number)), "Episode \(number)")
        }
        let missing = await api.episodeTitles(7)
        XCTAssertEqual(missing.label(for: third), "Episode 3")
    }

    func testRetryAfterRejectedManualChoiceRequiresAnotherSelection() {
        let app = AppState()
        app.sourceRecovery.recordManualSelection()
        let session = SeikaiPlayerSession(app: app)
        let model = PlayerUIModel(session: session)
        session.controls = model
        session.retry()
        XCTAssertEqual(model.activePanel, .sources)
        XCTAssertTrue(app.sourceRecovery.isManuallySelectedSource)
    }

    func testStartDistinguishesMismatchedReleaseFromTemporaryFailure() async throws {
        let api = client()
        let source = try JSONDecoder().decode(Release.self, from: Data(#"{"id":"abc","title":"HD"}"#.utf8))
        RecordingProtocol.statuses.withLock { $0 = [422, 503] }
        for expected in [422, 503] {
            do {
                _ = try await api.start("7:3", source: source)
                XCTFail("Expected a failed start")
            } catch SeikaiClientError.httpError(let status, let message) {
                XCTAssertEqual(status, expected)
                XCTAssertTrue(message.contains(expected == 422 ? "another source" : "Try again"))
            }
        }
    }

    private func playerWithReleases(defaults: UserDefaults = .standard) throws -> AppState {
        let app = AppState(client: client(), defaults: defaults)
        let show = try JSONDecoder().decode(BaseAnime.self, from: Data(#"{"id":7}"#.utf8))
        app.activeAnime = show
        app.pendingEpisode = AnimeEpisode(media: show, number: 3, title: "Episode 3")
        app.availableSources = try (1...5).map { id in
            try JSONDecoder().decode(Release.self, from: Data(
                #"{"id":"\#(id)","title":"Release \#(id)","kind":"torrent","provider":"Nyaa"}"#.utf8))
        }
        return app
    }

    func testManualQualityFollowsTheDeviceAcrossEpisodesWithoutPinningARelease() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = try playerWithReleases(defaults: defaults)
        let releases = try JSONDecoder().decode([Release].self, from: Data("""
        [{"id":"a","title":"Show [1080p]"},
         {"id":"b","title":"Show","resolution":"720p"},
         {"id":"c","title":"Episode 720"},
         {"id":"d","title":"Show 720p or 1080p"}]
        """.utf8))
        app.availableSources = releases
        XCTAssertEqual(releases.map(\.videoResolution), ["1080p", "720p", nil, nil])
        RecordingProtocol.statuses.withLock { $0 = [503, 503, 503] }
        await app.switchToSource(releases[1], manual: true)
        await app.switchToSource(releases[0], manual: false)
        await app.switchToSource(releases[2], manual: true)
        let preferred = UserDefaults(suiteName: suite)?.string(forKey: "pref.videoResolution")
        XCTAssertEqual(preferred, "720p")

        let next = try JSONDecoder().decode([Release].self, from: Data("""
        [{"id":"e","title":"Show 1080p"},
         {"id":"f","title":"Show · 720P"},
         {"id":"g","title":"Show","resolution":"720p"}]
        """.utf8))
        var attempts = ReleaseAttempts()
        XCTAssertEqual(attempts.firstAfterLookup(in: next, preferredResolution: nil), next[0])
        XCTAssertEqual(attempts.firstAfterLookup(in: next, preferredResolution: "480p"), next[0])
        XCTAssertEqual(attempts.firstAfterLookup(in: next, preferredResolution: preferred), next[1])
        let unhealthy = try JSONDecoder().decode([Release].self, from: Data("""
        [{"id":"h","title":"Source 720p","slow":true},
         {"id":"i","title":"Source 720p","unseeded":true}]
        """.utf8))
        XCTAssertEqual(attempts.firstAfterLookup(in: [next[0]] + unhealthy, preferredResolution: preferred), next[0])
        XCTAssertEqual(attempts.alternative(to: next[1], in: next, attempt: 1), next[0])
        attempts.recordFailure(next[1])
        XCTAssertEqual(attempts.firstAfterLookup(in: next, preferredResolution: preferred), next[0])
    }

    func testQualityMenuKeepsEquivalentSourcesAndUsesThePlayingHeight() throws {
        let releases = try JSONDecoder().decode([Release].self, from: Data("""
        [{"id":"a","title":"First","resolution":"720p"},
         {"id":"b","title":"Second","resolution":"720p"},
         {"id":"c","title":"Playing"},
         {"id":"d","title":"Show [1080p]"}]
        """.utf8))
        let choices = ReleaseQualities(sources: releases, current: releases[2], height: 720)
        XCTAssertEqual(choices.byResolution["720p"], releases[2])
        let menu = try XCTUnwrap(choices.menu(preferred: nil))
        XCTAssertEqual(menu.choices.map(\.id), ["1080p", "720p"])
        XCTAssertNil(menu.selectedID)
        XCTAssertEqual(menu.autoDetail, "Playing 720p")
        XCTAssertEqual(choices.menu(preferred: "720p")?.selectedID, "720p")
        XCTAssertNil(choices.menu(preferred: "480p")?.selectedID)
        let switched = ReleaseQualities(sources: releases, current: releases[3], height: 1080)
        XCTAssertEqual(switched.byResolution["720p"], releases[0])
        XCTAssertNil(ReleaseQualities(sources: [], current: releases[2], height: 0).menu(preferred: nil))
    }

    func testQualityPanelPinsThePlayingResolutionAndAutoClearsItWithoutReload() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = try playerWithReleases(defaults: defaults)
        let sources = try JSONDecoder().decode([Release].self, from: Data("""
        [{"id":"a","title":"First 720p"},{"id":"b","title":"Second 720p"},{"id":"c","title":"1080p"}]
        """.utf8))
        app.availableSources = sources
        RecordingProtocol.statuses.withLock { $0 = [503] }
        await app.switchToSource(sources[1], manual: true)
        XCTAssertNil(app.selectQuality(nil))
        XCTAssertNil(app.preferredResolution)
        XCTAssertFalse(app.sourceRecovery.isManuallySelectedSource)
        XCTAssertNil(app.selectQuality("720p"))
        XCTAssertEqual(app.activeSource, sources[1])
        XCTAssertEqual(app.preferredResolution, "720p")
        XCTAssertEqual(app.selectQuality("1080p"), sources[2])
        XCTAssertEqual(app.preferredResolution, "1080p")
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 1)
        XCTAssertNil(app.selectQuality(nil))
        XCTAssertNil(defaults.string(forKey: "pref.videoResolution"))
    }

    func testEngineFailureSkipsFailedOpensAndSubsequentRetryKeepsAdvancing() throws {
        let sources = try playerWithReleases().availableSources
        var attempts = ReleaseAttempts()
        attempts.recordFailure(sources[0])
        let next = attempts.replaceFailedStream(sources[1], in: sources)
        XCTAssertEqual(next, sources[2])
        attempts.recordFailure(sources[2])
        XCTAssertEqual(attempts.untried(in: sources), sources[3])
    }

    #if os(tvOS) && targetEnvironment(simulator)
    /// Opt in on the disposable simulator running the offline demo, as for the remote tests.
    func testAutomaticReleaseRecoveryPreservesDisconnectPause() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let udid = env["SIMULATOR_UDID"], !udid.isEmpty, env["SEIKAI_REPLAY_UDID"] == udid,
              SeikaiClient.origin?.absoluteString == "http://localhost:43983" else {
            throw XCTSkip("Set TEST_RUNNER_SEIKAI_REPLAY_UDID with Scripts/demo.py running")
        }
        enum Disconnect { case duringLoad, beforeRecovery, duringLookup, none }
        for disconnect in [Disconnect.duringLoad, .beforeRecovery, .duringLookup, .none] {
            let app = try playerWithReleases()
            // Mock only the playback lookup. The real media reader gets a 404 on the first file,
            // and the playback monitor must open the next release using the local demo clip.
            RecordingProtocol.statuses.withLock { $0 = [200, 200, 200] }
            RecordingProtocol.body.withLock {
                $0 = Data(#"{"id":"bad","sourceId":"1","url":"/v1/media/missing.mp4","positionMs":0}"#.utf8)
            }
            if disconnect == .duringLoad {
                // The engine publishes .loading just before installing its per-file observer.
                withObservationTracking { _ = app.engine.status } onChange: {
                    RecordingProtocol.disconnectHeadphones()
                }
            }
            await app.switchToSource(app.availableSources[0], manual: false)
            if disconnect == .duringLoad {
                XCTAssertTrue(app.engine.pauseRequested)
            } else if disconnect == .beforeRecovery {
                RecordingProtocol.disconnectHeadphones()
                XCTAssertTrue(app.engine.isPaused)
            } else if disconnect == .duringLookup {
                // Hold the replacement response until route loss has been delivered.
                RecordingProtocol.disconnectOnStart.withLock { $0 = true }
            }
            RecordingProtocol.body.withLock {
                $0 = Data(#"{"id":"good","sourceId":"2","url":"/v1/media/720p.mp4","positionMs":0}"#.utf8)
            }
            let deadline = Date().addingTimeInterval(15)
            while app.engine.ttffMs == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(app.activeItem?.id, "good")
            XCTAssertNotNil(app.engine.ttffMs)
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(app.engine.isPaused, disconnect != .none, "\(disconnect)")
            if disconnect != .none {
                XCTAssertLessThan(app.engine.currentTime, 0.5)
                app.engine.play()
            }
            let playing = Date().addingTimeInterval(5)
            while app.engine.currentTime < 1, Date() < playing { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThanOrEqual(app.engine.currentTime, 1)
            if disconnect == .none {
                app.activeEpisodeQueue = [AnimeEpisode(media: try XCTUnwrap(app.activeAnime), number: 4)]
                app.engine.seekForSkip(to: app.engine.displayDuration)
                let end = Date().addingTimeInterval(5)
                while !app.engine.eofReached, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
                XCTAssertTrue(app.engine.eofReached)
                RecordingProtocol.disconnectHeadphones()
                XCTAssertEqual(app.autoNext.state, .dismissed, "An ended engine still owns the next episode")
                XCTAssertTrue(app.engine.pauseRequested)
            } else if disconnect == .duringLookup {
                // A manual seek to the end is paused but is not a verified EOF.
                app.engine.seek(to: app.engine.displayDuration)
                let end = Date().addingTimeInterval(5)
                while app.engine.endReason == .none, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
                XCTAssertEqual(app.engine.endReason, .seekedPastEnd)
                RecordingProtocol.disconnectHeadphones()
                XCTAssertTrue(app.engine.pauseRequested)
                RecordingProtocol.statuses.withLock { $0 = [200, 200, 200] }
                RecordingProtocol.body.withLock {
                    $0 = Data(#"{"id":"manual","sourceId":"3","url":"/v1/media/480p.mp4","positionMs":0}"#.utf8)
                }
                await app.switchToSource(app.availableSources[2], manual: true)
                XCTAssertEqual(app.activeItem?.id, "manual")
                XCTAssertTrue(app.engine.pauseRequested)
            }
            let playback = try XCTUnwrap(app.activeItem?.id)
            app.closePlayer()
            // Don't let the asynchronous final save or stop overlap the next recording.
            let closed = Date().addingTimeInterval(3)
            while !RecordingProtocol.requests.withLock({ $0.contains { $0.url?.path == "/v1/playbacks/\(playback)" && $0.httpMethod == "DELETE" } }),
                  Date() < closed { try await Task.sleep(for: .milliseconds(50)) }
        }
    }
    #endif

    func testAutomaticOpensAreDistinctAndRetryAdvancesPastFailures() async throws {
        let app = try playerWithReleases()
        let first = app.availableSources[0]
        app.availableSources.insert(first, at: 1)
        RecordingProtocol.statuses.withLock { $0 = [503, 422, 503, 503, 503] }
        RecordingProtocol.headers.withLock { $0 = ["X-Seikai-Error": "metadata"] }
        await app.switchToSource(first, manual: false)
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 3)
        XCTAssertTrue(app.playerPresentationError?.contains("reach this release") == true)
        XCTAssertFalse(app.availableSources.contains { $0.id == "2" })
        await app.retryLastPlay()
        let requests = RecordingProtocol.requests.withLock { $0 }
        let ids = try requests.map { request in
            let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body["episodeId"], "7:3")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Seikai-Startup"))
            return try XCTUnwrap(body["sourceId"])
        }
        XCTAssertEqual(ids, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "X-Seikai-Selection") },
                       ["automatic", "retry", nil, "retry", nil])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "X-Seikai-Alternate") },
                       ["1", "1", nil, "1", nil])
    }

    func testManualAndBusyOpensNeverSpendAnotherRelease() async throws {
        let app = try playerWithReleases()
        RecordingProtocol.statuses.withLock { $0 = [503, 503] }
        await app.switchToSource(app.availableSources[1], manual: true)
        XCTAssertFalse(app.playerPresentationError?.contains("reach this release") == true)
        XCTAssertFalse(app.playerPresentationError?.contains("15 seconds") == true)
        await app.retryLastPlay()
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Seikai-Alternate"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Seikai-Selection"))
            let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body["sourceId"], "2")
        }
        let busy = try playerWithReleases()
        RecordingProtocol.statuses.withLock { $0 = [503] }
        RecordingProtocol.headers.withLock { $0 = ["Retry-After": "3"] }
        await busy.switchToSource(busy.availableSources[0], manual: false)
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 1)
        XCTAssertTrue(busy.playerPresentationError?.contains("3 seconds") == true)
    }

    func testExhaustedRetryPrefersNewResultsAndKeepsTheLastChoiceUnmarked() async throws {
        let app = try playerWithReleases()
        app.availableSources = [app.availableSources[0]]
        RecordingProtocol.statuses.withLock { $0 = [503, 200, 503] }
        RecordingProtocol.body.withLock {
            $0 = Data(#"{"items":[{"id":"1","title":"A"},{"id":"2","title":"B","kind":"torrent","provider":"Nyaa"}]}"#.utf8)
        }
        await app.switchToSource(app.availableSources[0], manual: false)
        await app.retryLastPlay()
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST", "POST"])
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/playbacks", "/v1/episodes/7:3/sources", "/v1/playbacks"])
        XCTAssertEqual(app.activeSource?.id, "2")
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Seikai-Alternate") == nil })
    }

    func testPlayCanVerifyReleaseMetadataAcrossOneBusyResponse() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [503, 200] }
        RecordingProtocol.headers.withLock { $0 = ["Retry-After": "1"] }
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":[{"id":"2","title":"Archive"}]}"#.utf8) }
        let sources = try await api.releases("7:3", forPlayback: true)
        XCTAssertEqual(sources.map(\.id), ["2"])
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/episodes/7:3/sources")
            let intent = try JSONDecoder().decode([String: Bool].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(intent, ["play": true])
        }
    }

    func testPlayUsesListingOnlyOnOlderServer() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [405, 200, 404, 200, 404, 404] }
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":[]}"#.utf8) }
        for _ in 0..<2 {
            let sources = try await api.releases("7:3", forPlayback: true)
            XCTAssertTrue(sources.isEmpty)
        }
        do {
            _ = try await api.releases("7:3", forPlayback: true)
            XCTFail("A missing episode must remain unavailable")
        } catch SeikaiClientError.httpError(404, _) {}
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.map(\.httpMethod) },
                       ["POST", "GET", "POST", "GET", "POST", "GET"])
    }

    func testCurrentServerMissingEpisodeDoesNotFallBackToListing() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [404] }
        RecordingProtocol.headers.withLock { $0 = ["Content-Type": "application/json; charset=utf-8"] }
        do {
            _ = try await api.releases("7:3", forPlayback: true)
            XCTFail("Expected episode error")
        } catch SeikaiClientError.httpError(404, _) {}
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.map(\.httpMethod) }, ["POST"])
    }

    func testSourceReadRetriesOneShortServerHintAndStopsOnEmpty() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [503, 200] }
        RecordingProtocol.headers.withLock { $0 = ["Retry-After": "1"] }
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":[]}"#.utf8) }
        let sources = try await api.releases("7:3")
        XCTAssertTrue(sources.isEmpty)
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.map(\.httpMethod) }, ["GET", "GET"])
    }

    func testSkipModeHonorsExplicitChoiceBeforeLegacySwitch() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SkipMode(defaults: defaults), .button)
        defaults.set(false, forKey: "pref.autoSkip")
        XCTAssertEqual(SkipMode(defaults: defaults), .button)
        defaults.set(true, forKey: "pref.autoSkip")
        XCTAssertEqual(SkipMode(defaults: defaults), .auto)
        defaults.set("off", forKey: "pref.skipMode")
        XCTAssertEqual(SkipMode(defaults: defaults), .off)
        defaults.set("button", forKey: "pref.skipMode")
        XCTAssertEqual(SkipMode(defaults: defaults), .button)
    }

    func testSkipsRequireConfirmedPlaybackAndMatchItsEffectiveDuration() throws {
        let initial = try XCTUnwrap(SkipRequest(playback: "first", duration: 180, confirmed: true))
        XCTAssertNil(SkipRequest(playback: "first", duration: 180, confirmed: false))
        XCTAssertNil(SkipRequest(playback: "first", duration: .nan, confirmed: true))
        XCTAssertNil(SkipRequest(playback: nil, duration: 180, confirmed: true))
        XCTAssertEqual(initial, SkipRequest(playback: "first", duration: 180.0001, confirmed: true))
        XCTAssertNotEqual(initial, SkipRequest(playback: "second", duration: 180, confirmed: true))
        for corrected in [179.4, 181.3, 90] {
            XCTAssertNotEqual(initial, SkipRequest(playback: "first", duration: corrected, confirmed: true))
        }
    }

    func testPlaybackSkipsUseGrantAndOnlyKnownInBoundsSegments() async throws {
        let api = client()
        RecordingProtocol.statuses.withLock { $0 = [200] }
        let json = """
        {"items":[
            {"kind":"opening","startMs":0,"endMs":6250},
            {"kind":"recap","startMs":8125,"endMs":17000},
            {"kind":"mixed-opening","startMs":18000,"endMs":23000},
            {"kind":"mixed-ending","startMs":56000,"endMs":61200},
            {"kind":"ending","startMs":63000,"endMs":70500},
            {"kind":"unknown","startMs":24000,"endMs":30000},
            {"kind":"opening","startMs":-1,"endMs":2000},
            {"kind":"ending","startMs":65000,"endMs":70501},
            {"kind":"recap","startMs":31000,"endMs":30000}
        ]}
        """
        RecordingProtocol.body.withLock { $0 = Data(json.utf8) }
        let marks = await api.playbackSkips(playback: "opaque", durationMs: 70500)
        let segments = marks.segments
        XCTAssertNil(marks.finalCredits)
        XCTAssertEqual(segments.map(\.autoSkips), [true, true, false, false, true])
        let request = try XCTUnwrap(RecordingProtocol.requests.withLock { $0.first })
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url, try SeikaiClient.resolve("/v1/playbacks/opaque/skips?durationMs=70500"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(segments.map(\.title), ["Skip Opening", "Skip Recap", "Skip Opening", "Skip Ending", "Skip Ending"])
        XCTAssertEqual(segments.map(\.start), [0, 8.125, 18, 56, 63])
        XCTAssertEqual(segments.map(\.end), [6.25, 17, 23, 61.2, 70.5])
        XCTAssertEqual(Set(segments.map(\.key)).count, 5)
    }

    func testFinalCreditOwnershipAndPostCreditProtection() async throws {
        let api = client()
        func marks(end: Int, manual: Bool = false) async -> PlaybackSkips {
            RecordingProtocol.statuses.withLock { $0 = [200] }
            let json = """
            {"items":[{"kind":"opening","startMs":0,"endMs":90000},
                      {"kind":"ending","startMs":1350000,"endMs":\(end),"manualOnly":\(manual)}]}
            """
            RecordingProtocol.body.withLock { $0 = Data(json.utf8) }
            return await api.playbackSkips(playback: "active", durationMs: 1440000)
        }
        let final = await marks(end: 1439000)
        XCTAssertEqual(final.finalCredits?.start, 1350)
        XCTAssertEqual(final.playerSegments(mode: .off, autoplay: true, hasNext: true), [])
        XCTAssertEqual(final.playerSegments(mode: .button, autoplay: false, hasNext: true).map(\.title), ["Skip Opening"])
        XCTAssertEqual(final.playerSegments(mode: .auto, autoplay: true, hasNext: true).map(\.title), ["Skip Opening"])
        XCTAssertEqual(final.playerSegments(mode: .auto, autoplay: false, hasNext: true).count, 2)
        XCTAssertEqual(final.playerSegments(mode: .auto, autoplay: true, hasNext: false).count, 2)

        let scene = await marks(end: 1410000)
        XCTAssertNil(scene.finalCredits)
        XCTAssertEqual(scene.playerSegments(mode: .auto, autoplay: true, hasNext: true).last?.end, 1410)
        let mismatch = await marks(end: 1440000, manual: true)
        XCTAssertNil(mismatch.finalCredits)
        XCTAssertEqual(mismatch.segments.last?.autoSkips, false)
    }

    func testMissingSkipDataDoesNotBypassRevocation() async {
        var device: String?
        let api = client { device = $0 }
        RecordingProtocol.statuses.withLock { $0 = [200, 200, URLError.timedOut.rawValue, 404, 503, 401] }
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":"invalid"}"#.utf8) }
        let malformed = await api.playbackSkips(playback: "opaque", durationMs: 180000)
        XCTAssertTrue(malformed.segments.isEmpty)
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":[]}"#.utf8) }
        for _ in 0..<5 {
            XCTAssertNil(device)
            let marks = await api.playbackSkips(playback: "opaque", durationMs: 180000)
            XCTAssertTrue(marks.segments.isEmpty)
        }
        XCTAssertEqual(device, "tv1")
        XCTAssertEqual(RecordingProtocol.requests.withLock { $0.count }, 6)
    }

    func testServerConfigurationAcceptsOnlyAHostAndOptionalPort() {
        XCTAssertEqual(SeikaiClient.serverOrigin("TV.example.org:9443")?.absoluteString, "https://tv.example.org:9443")
        for bad in ["", "https://example.org", "name@example.org", "a/b", "a?b", "a#b", "a%40b", "a:", "a:0", "a:65536"] {
            XCTAssertNil(SeikaiClient.serverOrigin(bad), bad)
        }
        #if targetEnvironment(simulator)
        XCTAssertEqual(SeikaiClient.origin?.absoluteString, "http://localhost:43983")
        #endif
    }

    func testGrantIsScopedToOriginAndRevocationCarriesOriginalDevice() async throws {
        var device: String?
        let api = client { device = $0 }
        XCTAssertNil(api.artwork("//other.invalid/v1/covers/1"))
        XCTAssertThrowsError(try SeikaiClient.resolve("https://example.com/v1/media/1"))
        XCTAssertThrowsError(try SeikaiClient.resolve("//localhost:1/media"))
        let address = try SeikaiClient.resolve("/v1/media/1/abc?route=a%2Fb")
        XCTAssertEqual(address.absoluteString, try XCTUnwrap(SeikaiClient.origin).absoluteString + "/v1/media/1/abc?route=a%2Fb")
        do {
            _ = try await api.image(SeikaiClient.resolve("/v1/covers/1"))
            XCTFail("A revoked grant must not load images")
        } catch SeikaiClientError.httpError(401, _) {}
        XCTAssertEqual(device, "tv1")
        let request = try XCTUnwrap(RecordingProtocol.requests.withLock { $0.first })
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertNil(request.url?.query)
    }

    func testBackwardSeekWinsAndFinalSavePrecedesScopedStop() async throws {
        let writer = PlaybackWriter(client: client(), playback: "opaque", episode: "7:2")
        writer.save(position: 20.25, duration: 90, ended: false)
        writer.save(position: 5.625, duration: 90, ended: false)
        await writer.finish().value
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.map(\.httpMethod), ["PUT", "PUT", "DELETE"])
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/progress/7:2", "/v1/progress/7:2", "/v1/playbacks/opaque"])
        for request in requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        }
        let saves = try requests.prefix(2).map { request -> [String: Any] in
            let data = try XCTUnwrap(request.httpBody)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(saves.compactMap { $0["seq"] as? Int }, [1, 2])
        XCTAssertEqual(saves.compactMap { $0["positionMs"] as? Int }, [20250, 5625])
        XCTAssertEqual(saves.last?["durationMs"] as? Int, 90000)
        XCTAssertEqual(saves.last?["playbackId"] as? String, "opaque")
    }

    func testLostSaveRetriesWithFreshSequenceAndConflictStopsFutureSaves() async throws {
        let writer = PlaybackWriter(client: client(), playback: "old", episode: "7:2")
        RecordingProtocol.statuses.withLock { $0 = [503, 204, 204, 409] }
        writer.save(position: 31, duration: 90, ended: false)
        await writer.flush()
        writer.save(position: 64, duration: 90, ended: false)
        await writer.flush()
        writer.save(position: 15, duration: 90, ended: false)
        await writer.flush()
        writer.save(position: 79, duration: 90, ended: false)
        await writer.finish().value
        let requests = RecordingProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.map(\.httpMethod), ["PUT", "PUT", "PUT", "PUT", "DELETE"])
        let attempts = try requests.dropLast().map { request in
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        }
        XCTAssertEqual(attempts.compactMap { $0["seq"] as? Int }, [1, 2, 3, 4])
        XCTAssertEqual(attempts.compactMap { $0["positionMs"] as? Int }, [31000, 31000, 64000, 15000])
    }
}

private final class RecordingProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URLRequest]>([])
    static let statuses = Mutex<[Int]>([])
    static let headers = Mutex<[String: String]>([:])
    static let body = Mutex<Data?>(nil)
    #if os(tvOS) && targetEnvironment(simulator)
    static let disconnectOnStart = Mutex(false)
    static func disconnectHeadphones() {
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ])
    }
    #endif
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var recorded = request
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 2048)
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count > 0 { recorded.httpBody = Data(bytes.prefix(count)) }
        }
        Self.requests.withLock { $0.append(recorded) }
        #if os(tvOS) && targetEnvironment(simulator)
        if request.url?.path == "/v1/playbacks", request.httpMethod == "POST",
           Self.disconnectOnStart.withLock({ flag in defer { flag = false }; return flag }) {
            Self.disconnectHeadphones()
        }
        #endif
        let code = Self.statuses.withLock { statuses in
            statuses.isEmpty ? (request.url!.path.contains("covers") ? 401 : 204) : statuses.removeFirst()
        }
        if code == URLError.timedOut.rawValue {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let fields = Self.headers.withLock { $0 }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body = Self.body.withLock({ $0 }) { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
