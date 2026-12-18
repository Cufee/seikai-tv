import Synchronization
import Foundation
import XCTest
@testable import Seikai

final class SeikaiTests: XCTestCase {

    func testRemoteInputRouterBackUnwindAndCECMappings() {
        // Back unwinds strictly one layer at a time: panel -> HUD -> exit; scrub -> cancel; loading -> cancel
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .panelOpen), .closePanel)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .hudVisible), .hideHUD)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .immersive), .exitPlayer)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .scrubbing), .cancelScrub)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .loading), .cancelLoading)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .upNextVisible), .dismissUpNext)
        XCTAssertEqual(RemoteInputRouter.route(command: .menu, mode: .skipPillVisible), .dismissSkipInterval)

        // Select behavior adapts by active overlay
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .skipPillVisible), .triggerSkipInterval)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .upNextVisible), .playNextEpisode(confirmToastFirst: false))
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .scrubbing), .commitScrub)
        XCTAssertEqual(RemoteInputRouter.route(command: .select, mode: .immersive), .togglePlayPause)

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

    func testAutoNextPreloadAt50PercentAndCountdownAtEnd() {
        var ctrl = AutoNextController(
            preloadThreshold: 0.50,
            triggerProgressThreshold: 0.92,
            triggerRemainingSeconds: 12.0,
            countdownDurationSeconds: 3
        )

        // At 40%: nothing yet
        var eff = ctrl.update(currentTime: 40, duration: 100, isPaused: false, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertFalse(eff.shouldPreloadNext)
        XCTAssertEqual(ctrl.state, .idle)

        // At 52%: single-shot preload triggers
        eff = ctrl.update(currentTime: 52, duration: 100, isPaused: false, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertTrue(eff.shouldPreloadNext)
        XCTAssertEqual(ctrl.state, .idle)

        // At 60%: preload does NOT trigger a second time
        eff = ctrl.update(currentTime: 60, duration: 100, isPaused: false, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertFalse(eff.shouldPreloadNext)

        // At 94% (6s left): countdown starts at 3s
        eff = ctrl.update(currentTime: 94, duration: 100, isPaused: false, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 3))

        // A held countdown ("Still Watching?" pauses, or a panel is open) survives the pause
        _ = ctrl.update(currentTime: 94, duration: 100, isPaused: true, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true, isHeld: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 3))

        // Pause BEFORE EOF cancels countdown
        _ = ctrl.update(currentTime: 94, duration: 100, isPaused: true, eofReached: false, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertEqual(ctrl.state, .idle)

        // Reach EOF while AVPlayer sets isPaused = true -> countdown STILL runs
        _ = ctrl.update(currentTime: 100, duration: 100, isPaused: true, eofReached: true, hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertEqual(ctrl.state, .countdown(secondsRemaining: 3))

        XCTAssertFalse(ctrl.tickCountdownSecond().shouldAdvanceNow) // -> 2
        XCTAssertFalse(ctrl.tickCountdownSecond().shouldAdvanceNow) // -> 1
        XCTAssertTrue(ctrl.tickCountdownSecond().shouldAdvanceNow)  // -> advancing
        XCTAssertEqual(ctrl.state, .advancing)
    }

    /// True A/V length is 23:40 (1420s), while an overlong subtitle packet inflates container duration to 47:16.24 (2836.24s).
    /// At genuine end of A/V, progress against container duration is only 50.07%.
    /// Verifies:
    /// 1. Verified A/V end at 50.07% triggers preload + auto-next countdown + marks AniList progress complete.
    /// 2. Network interruption, user stop, and seeking past end at 50.07% do NOT auto-advance or mark progress complete.
    /// 3. When the playback engine supplies true `effectiveAudioVideoDuration` (1420s), 50% preload fires on time at 11:50 (710s).
    func testInflatedSubtitleDurationAutoplayAndEndReasonDiscrimination() {
        let trueAVDuration = 1420.0          // 23:40
        let containerDuration = 2836.24      // 47:16.24 (inflated by overlong ASS packet)

        // Case A: Only container duration known; genuine verified end of A/V at 1420s (50.07%)
        var autoNext = AutoNextController(countdownDurationSeconds: 3)
        var continuity = ContinuityController()

        // Mid-playback at 20:00 (1200s = 42.3% of container): no preload, no countdown
        let midEff = autoNext.update(
            currentTime: 1200,
            duration: containerDuration,
            isPaused: false,
            eofReached: false,
            hasNextEpisode: true,
            autoPlayEnabled: true,
            endReason: .none
        )
        XCTAssertFalse(midEff.shouldPreloadNext)
        XCTAssertEqual(autoNext.state, .idle)

        // Verified A/V end at 23:40 (1420s = 50.07% of container) while player pauses at EOF
        let eofEff = autoNext.update(
            currentTime: trueAVDuration,
            duration: containerDuration,
            isPaused: true,
            eofReached: true,
            hasNextEpisode: true,
            autoPlayEnabled: true,
            endReason: .verifiedAudioVideoEnd
        )
        XCTAssertTrue(eofEff.shouldPreloadNext, "Preload must still trigger if inflated duration delayed it until verified EOF")
        XCTAssertEqual(autoNext.state, .countdown(secondsRemaining: 3), "Verified A/V end at 50% must trigger auto-next countdown")

        let contEOF = continuity.evaluate(
            currentTime: trueAVDuration,
            duration: containerDuration,
            nowWallTime: 2000,
            forceFlush: true,
            endReason: .verifiedAudioVideoEnd
        )
        XCTAssertTrue(contEOF.shouldMarkProgressComplete, "Verified A/V end at 50% of inflated container must mark episode complete")

        // Case B: Negative controls — network interruption, user stop, or seek past end MUST NOT auto-advance or mark complete
        for blockedReason in [PlaybackEndReason.networkInterruption, .userStopped, .seekedPastEnd] {
            var blockedAuto = AutoNextController(countdownDurationSeconds: 3)
            var blockedCont = ContinuityController()

            let blockedEff = blockedAuto.update(
                currentTime: trueAVDuration,
                duration: containerDuration,
                isPaused: true,
                eofReached: true,
                hasNextEpisode: true,
                autoPlayEnabled: true,
                endReason: blockedReason
            )
            XCTAssertFalse(blockedEff.shouldPreloadNext, "\(blockedReason) must not trigger preload")
            XCTAssertFalse(blockedEff.shouldAdvanceNow, "\(blockedReason) must not advance")
            XCTAssertEqual(blockedAuto.state, .idle, "\(blockedReason) must NOT start auto-next countdown")

            let blockedContAct = blockedCont.evaluate(
                currentTime: trueAVDuration,
                duration: containerDuration,
                nowWallTime: 2000,
                forceFlush: true,
                endReason: blockedReason
            )
            XCTAssertFalse(blockedContAct.shouldMarkProgressComplete, "\(blockedReason) must NOT mark episode complete")
        }

        // Case C: Engine supplies true A/V track duration (1420s) separately from container duration (2836.24s)
        var trackAwareAuto = AutoNextController(countdownDurationSeconds: 3)
        var trackAwareCont = ContinuityController()

        // At 11:55 (715s = 50.35% of true A/V, 25.2% of container): preload fires on time!
        let earlyPreload = trackAwareAuto.update(
            currentTime: 715,
            duration: containerDuration,
            isPaused: false,
            eofReached: false,
            hasNextEpisode: true,
            autoPlayEnabled: true,
            endReason: .none,
            effectiveAudioVideoDuration: trueAVDuration
        )
        XCTAssertTrue(earlyPreload.shouldPreloadNext, "With true A/V duration, 50% preload must fire at 11:55 rather than 23:38")

        // At 20:10 (1210s = 85.2% of true A/V, 42.6% of container): AniList progress marks complete on time!
        let onTimeComplete = trackAwareCont.evaluate(
            currentTime: 1210,
            duration: containerDuration,
            nowWallTime: 1500,
            effectiveAudioVideoDuration: trueAVDuration
        )
        XCTAssertTrue(onTimeComplete.shouldMarkProgressComplete, "With true A/V duration, 85% completion must fire at 20:10")
    }

    // MARK: - Continuity & Progress Thresholds

    func testContinuityPeriodicSync85PercentCompletionAndResumeWindow() {
        var ctrl = ContinuityController()

        // Resume logic: >5s and <90% resumes; >=90% restarts from 0
        let midItem = ContinuityWatchHistoryItem(mediaId: 1, episodeNumber: 1, filepath: nil, currentTime: 500, duration: 1000, kind: "onlinestream", timeUpdated: nil)
        XCTAssertEqual(ctrl.recommendedResumeTime(from: midItem), 500)

        let doneItem = ContinuityWatchHistoryItem(mediaId: 1, episodeNumber: 1, filepath: nil, currentTime: 920, duration: 1000, kind: "onlinestream", timeUpdated: nil)
        XCTAssertEqual(ctrl.recommendedResumeTime(from: doneItem), 0)

        // First sync at t=2s
        let a1 = ctrl.evaluate(currentTime: 2, duration: 100, nowWallTime: 1000)
        XCTAssertTrue(a1.shouldSyncContinuity)
        XCTAssertFalse(a1.shouldMarkProgressComplete)

        // 5s later: no sync yet
        let a2 = ctrl.evaluate(currentTime: 7, duration: 100, nowWallTime: 1005)
        XCTAssertFalse(a2.shouldSyncContinuity)

        // 15s later: periodic sync fires
        let a3 = ctrl.evaluate(currentTime: 17, duration: 100, nowWallTime: 1015)
        XCTAssertTrue(a3.shouldSyncContinuity)

        // 86% progress: marks complete once
        let a4 = ctrl.evaluate(currentTime: 86, duration: 100, nowWallTime: 1020)
        XCTAssertTrue(a4.shouldMarkProgressComplete)

        // 90% progress: does not mark complete twice
        let a5 = ctrl.evaluate(currentTime: 90, duration: 100, nowWallTime: 1025)
        XCTAssertFalse(a5.shouldMarkProgressComplete)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    // MARK: - Discovery

    func testSeasonsFollowTheCalendarAndWrapAcrossYears() throws {
        func season(_ iso: String) throws -> AnimeSeason {
            AnimeSeason(containing: try Date(iso, strategy: .iso8601))
        }
        XCTAssertEqual(try season("2026-12-05T12:00:00Z"), AnimeSeason(name: .fall, year: 2026))
        XCTAssertEqual(try season("2026-03-31T12:00:00Z"), AnimeSeason(name: .winter, year: 2026))
        XCTAssertEqual(try season("2026-04-01T12:00:00Z"), AnimeSeason(name: .spring, year: 2026))
        XCTAssertEqual(try season("2026-07-15T12:00:00Z"), AnimeSeason(name: .summer, year: 2026))

        let winter = AnimeSeason(name: .winter, year: 2027)
        XCTAssertEqual(winter.previous, AnimeSeason(name: .fall, year: 2026), "Before Winter comes last year's Fall")
        XCTAssertEqual(AnimeSeason(name: .fall, year: 2026).next, winter)
        XCTAssertEqual(AnimeSeason(name: .summer, year: 2026).previous, AnimeSeason(name: .spring, year: 2026))
        XCTAssertEqual(DiscoverShelfKind.bestOfLastSeason.title(in: winter), "Best of Fall 2026")
    }

    func testEveryDiscoverRowBelongsToExactlyOneCategory() {
        let placed = DiscoverCategory.allCases.flatMap(\.kinds)
        XCTAssertEqual(placed.count, Set(placed).count, "No row is shown in two categories")
        XCTAssertEqual(Set(placed), Set(DiscoverShelfKind.allCases), "No row is left out")
        XCTAssertTrue(DiscoverCategory.seasonal.kinds.contains(.bestOfLastSeason), "Best of last season stays")
        // What Discover opens on must already be loaded for Home, so opening the tab never waits.
        let landing = try? XCTUnwrap(DiscoverCategory.allCases.first?.kinds.first)
        XCTAssertTrue(landing.map(DiscoverShelfKind.firstWave.contains) ?? false)
        XCTAssertEqual(DiscoverShelfKind.bestOfLastSeason.title(in: AnimeSeason(name: .fall, year: 2026)), "Best of Summer 2026")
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
        let reveal = DelayedReveal(delay: 0.2, minimumVisible: 0.3)

        // A quick start: over before the delay, so nothing is ever shown.
        reveal.update(waiting: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(reveal.isVisible)
        reveal.update(waiting: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(reveal.isVisible, "A wait shorter than the delay must not flash an indicator afterwards")

        // A real wait is shown; ending right after, it stays long enough to be seen, then goes.
        reveal.update(waiting: true)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(reveal.isVisible)
        reveal.update(waiting: false)
        XCTAssertTrue(reveal.isVisible, "Once shown it stays for its minimum time")
        // Stalling again inside that time keeps it up without a gap.
        reveal.update(waiting: true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(reveal.isVisible)
        reveal.update(waiting: false)
        try await Task.sleep(for: .milliseconds(120))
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
        _ = controller.update(currentTime: 1430, duration: 1440, isPaused: false, eofReached: false,
                              hasNextEpisode: true, autoPlayEnabled: true)
        guard case .countdown = controller.state else { return XCTFail("Countdown should start near the end") }

        controller.dismiss()
        let atEnd = controller.update(currentTime: 1440, duration: 1440, isPaused: true, eofReached: true,
                                      hasNextEpisode: true, autoPlayEnabled: true)
        XCTAssertFalse(atEnd.shouldAdvanceNow)
        XCTAssertEqual(controller.state, .dismissed)
    }

    func testSkippingBackDuringUpNextStopsItUntilTheRealEnd() {
        var controller = AutoNextController()
        func tick(_ time: Double, paused: Bool = false, eof: Bool = false) {
            _ = controller.update(currentTime: time, duration: 1440, isPaused: paused, eofReached: eof,
                                  hasNextEpisode: true, autoPlayEnabled: true)
        }
        // At the end of the file: Up Next counts down.
        tick(1440, paused: true, eof: true)
        guard case .countdown = controller.state else { return XCTFail("Countdown should start at the end") }

        controller.rewound()
        XCTAssertEqual(controller.state, .idle)
        // The skip coalesces before the seek is sent; the player still reports the old end.
        tick(1440, paused: true, eof: true)
        XCTAssertEqual(controller.state, .idle)
        controller.seekSent()
        // The seek is sent but hasn't landed: the old end once more.
        tick(1440, paused: true, eof: true)
        XCTAssertEqual(controller.state, .idle)
        // The seek landed 10 s back, still inside the last 12 s and playing: still no countdown.
        tick(1430)
        tick(1432)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(controller.tickCountdownSecond().shouldAdvanceNow)

        // A fresh end of the file brings Up Next back.
        tick(1440, paused: true, eof: true)
        guard case .countdown = controller.state else { return XCTFail("Up Next should return at the real end") }
    }

    func testUpNextStaysAwayWhenTheOldEndArrivesBetweenASkipBackAndItsSeek() {
        var controller = AutoNextController()
        func tick(_ time: Double, paused: Bool = false, eof: Bool = false) {
            _ = controller.update(currentTime: time, duration: 1440, isPaused: paused, eofReached: eof,
                                  hasNextEpisode: true, autoPlayEnabled: true)
        }
        tick(1439.8)
        guard case .countdown = controller.state else { return XCTFail("Countdown should start near the end") }
        controller.rewound()
        // Before the coalesced seek is sent the file plays on to its end.
        tick(1439.9)
        tick(1440, paused: true, eof: true)
        XCTAssertEqual(controller.state, .idle)
        controller.seekSent()
        tick(1430)
        for _ in 0..<6 { XCTAssertFalse(controller.tickCountdownSecond().shouldAdvanceNow) }
        XCTAssertEqual(controller.state, .idle)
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
        XCTAssertLessThan(engine.displayDuration, 130, "Display duration should show real A/V length (~120s), not inflated 240s")
        XCTAssertLessThan(engine.currentTime, 130, "Verified EOF should happen at true A/V end (~120s), not container end")
        XCTAssertNotNil(engine.effectiveAudioVideoDuration, "Engine should record effective A/V duration when EOF precedes inflated container duration")
        XCTAssertFalse(engine.audioTracks.isEmpty, "MKV should enumerate audio tracks")
        XCTAssertFalse(engine.subtitleTracks.isEmpty, "MKV should enumerate ASS subtitle tracks")

        // Verify AutoNextController & ContinuityController accept this verified EOF at ~50% progress
        var autoNext = AutoNextController(countdownDurationSeconds: 5)
        let effect = autoNext.update(
            currentTime: engine.currentTime,
            duration: engine.duration,
            isPaused: engine.isPaused,
            eofReached: engine.eofReached,
            hasNextEpisode: true,
            autoPlayEnabled: true,
            endReason: engine.endReason,
            effectiveAudioVideoDuration: engine.effectiveAudioVideoDuration
        )
        XCTAssertTrue(effect.shouldPreloadNext)
        XCTAssertEqual(autoNext.state, .countdown(secondsRemaining: 5))

        var continuity = ContinuityController()
        let cAction = continuity.evaluate(
            currentTime: engine.currentTime,
            duration: engine.duration,
            nowWallTime: 1000,
            endReason: engine.endReason,
            effectiveAudioVideoDuration: engine.effectiveAudioVideoDuration
        )
        XCTAssertTrue(cAction.shouldMarkProgressComplete)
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
        var ctrl = StallRecoveryController(stallThresholdSeconds: 18, maxCurrentSourceRetries: 1, maxAutomaticSourceSwitches: 1)
        ctrl.resetForNewEpisode(initialResumeTime: 300)

        // Advance playback to 412.5 s so lastConfirmedPlayhead is tracked accurately.
        XCTAssertEqual(
            ctrl.evaluate(now: 10, currentTime: 412.5, status: .playing, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 100, hasActiveDownloadSpeed: true, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(ctrl.lastConfirmedPlayhead, 412.5)

        // Brief buffering (< 18 s) does not trigger recovery.
        XCTAssertEqual(
            ctrl.evaluate(now: 20, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 35, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )

        // Active download speed resets the stall clock (making progress, not stalled).
        XCTAssertEqual(
            ctrl.evaluate(now: 40, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 10, hasActiveDownloadSpeed: true, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 55, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 10, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )

        // User pause and scrubbing reset the stall clock and never trigger recovery.
        XCTAssertEqual(
            ctrl.evaluate(now: 80, currentTime: 412.5, status: .buffering, isPaused: true, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 110, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: true, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )

        // Fresh seek gets a full 18 s grace window before firing.
        XCTAssertEqual(
            ctrl.evaluate(now: 120, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: true, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 135, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: true, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )

        // Real no-progress stall (>= 18 s from t=120 -> t=139): Step 1 retries current source first at 412.5 s.
        XCTAssertEqual(
            ctrl.evaluate(now: 139, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .retryCurrentSource(resumeAt: 412.5)
        )
        XCTAssertTrue(ctrl.isRecovering)
        // While recovery is in flight, additional ticks are ignored (no loop).
        XCTAssertEqual(
            ctrl.evaluate(now: 165, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )

        // Retry completes, but current source stalls again: Step 2 switches to at most ONE alternative.
        ctrl.finishRecoveryAttempt(exhausted: false)
        XCTAssertEqual(
            ctrl.evaluate(now: 170, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 189, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .switchToAlternativeSource(resumeAt: 412.5)
        )

        // After 1 auto-switch completes, a third stall does NOT loop: surfaces manual picker and exhausts.
        ctrl.finishRecoveryAttempt(exhausted: false)
        XCTAssertEqual(
            ctrl.evaluate(now: 200, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 220, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .surfaceManualSourcePicker
        )
        XCTAssertTrue(ctrl.isExhausted)
        XCTAssertEqual(
            ctrl.evaluate(now: 260, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none,
            "Once exhausted, stall recovery must stay quiet and never loop"
        )

        // Manual choice: retries manual choice once, then NEVER auto-switches away from it.
        ctrl.recordManualSelection()
        XCTAssertTrue(ctrl.isManuallySelectedSource)
        XCTAssertFalse(ctrl.isExhausted)

        XCTAssertEqual(
            ctrl.evaluate(now: 300, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 320, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .retryCurrentSource(resumeAt: 412.5)
        )
        ctrl.finishRecoveryAttempt(exhausted: false)
        XCTAssertEqual(
            ctrl.evaluate(now: 330, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .none
        )
        XCTAssertEqual(
            ctrl.evaluate(now: 350, currentTime: 412.5, status: .buffering, isPaused: false, isScrubbing: false, isSeeking: false, eofReached: false, bufferingPercent: 0, hasActiveDownloadSpeed: false, supportsSourceSwitching: true),
            .surfaceManualSourcePicker,
            "Manual choice must never be silently overridden by an automatic source switch"
        )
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
        RecordingProtocol.body.withLock { $0 = nil }
        return SeikaiClient(grant: grant, configuration: configuration, revoked: revoked)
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
        let initial = try XCTUnwrap(SkipRequest(playback: "first", duration: 180, confirmed: true, mode: .auto))
        XCTAssertNil(SkipRequest(playback: "first", duration: 180, confirmed: false, mode: .button))
        XCTAssertNil(SkipRequest(playback: "first", duration: 180, confirmed: true, mode: .off))
        XCTAssertNil(SkipRequest(playback: "first", duration: .nan, confirmed: true, mode: .auto))
        XCTAssertNil(SkipRequest(playback: nil, duration: 180, confirmed: true, mode: .auto))
        XCTAssertEqual(initial, SkipRequest(playback: "first", duration: 180.0001, confirmed: true, mode: .button))
        XCTAssertNotEqual(initial, SkipRequest(playback: "second", duration: 180, confirmed: true, mode: .auto))
        for corrected in [179.4, 181.3, 90] {
            XCTAssertNotEqual(initial, SkipRequest(playback: "first", duration: corrected, confirmed: true, mode: .auto))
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
        let segments = await api.skipSegments(playback: "opaque", durationMs: 70500)
        let request = try XCTUnwrap(RecordingProtocol.requests.withLock { $0.first })
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url, try SeikaiClient.resolve("/v1/playbacks/opaque/skips?durationMs=70500"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(segments.map(\.title), ["Skip Opening", "Skip Recap", "Skip Opening", "Skip Ending", "Skip Ending"])
        XCTAssertEqual(segments.map(\.start), [0, 8.125, 18, 56, 63])
        XCTAssertEqual(segments.map(\.end), [6.25, 17, 23, 61.2, 70.5])
        XCTAssertEqual(Set(segments.map(\.key)).count, 5)
    }

    func testMissingSkipDataDoesNotBypassRevocation() async {
        var device: String?
        let api = client { device = $0 }
        RecordingProtocol.statuses.withLock { $0 = [200, 200, URLError.timedOut.rawValue, 404, 503, 401] }
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":"invalid"}"#.utf8) }
        let malformed = await api.skipSegments(playback: "opaque", durationMs: 180000)
        XCTAssertTrue(malformed.isEmpty)
        RecordingProtocol.body.withLock { $0 = Data(#"{"items":[]}"#.utf8) }
        for _ in 0..<5 {
            XCTAssertNil(device)
            let segments = await api.skipSegments(playback: "opaque", durationMs: 180000)
            XCTAssertTrue(segments.isEmpty)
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
    static let body = Mutex<Data?>(nil)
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
        let code = Self.statuses.withLock { statuses in
            statuses.isEmpty ? (request.url!.path.contains("covers") ? 401 : 204) : statuses.removeFirst()
        }
        if code == URLError.timedOut.rawValue {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body = Self.body.withLock({ $0 }) { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
