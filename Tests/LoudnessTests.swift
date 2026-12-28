import XCTest
@testable import Seikai

@MainActor
final class LoudnessTests: XCTestCase {
    private var defaults: UserDefaults!
    private var scans: [FakeScan] = []

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "LoudnessTests")
        defaults.removePersistentDomain(forName: "LoudnessTests")
        scans = []
    }

    func testMeasuredGainArrivesSlowlyThenHoldsThroughRetries() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 0)

        matcher.update(player)
        XCTAssertEqual(scans.count, 0, "nothing has played yet")
        player.play("stereo")
        matcher.update(player)
        try XCTUnwrap(scans.first).finish(-14, 0)
        matcher.update(player)
        XCTAssertEqual(player.gain, -0.125)
        player.isPaused = true
        matcher.update(player)
        XCTAssertEqual(player.gain, -0.125)
        player.isPaused = false
        glide(matcher, player)
        XCTAssertEqual(player.gain, -6)

        // The stream failed, and the same file loads again. The sound comes back in another mix.
        matcher.stop()
        player.positionConfirmed = false
        player.gain = 0
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -6)
        player.play("5.1")
        glide(matcher, player)
        XCTAssertEqual(scans.count, 1)
        XCTAssertEqual(player.gain, -6)
    }

    func testAQuietVideoIsRaisedAsFarAsItsPeakAllowsAndOnlyInTheMeasuredSound() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("5.1")
        matcher.update(player)
        try XCTUnwrap(scans.last).finish(-30, -8)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 7)

        // Headphones: the stereo mix may peak higher, so the raise ends at once and the mix is measured.
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(player.gain, 0)
        try XCTUnwrap(scans.last).finish(-27, -4)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 3)
        player.play("5.1")
        glide(matcher, player)
        XCTAssertEqual(player.gain, 7)
        XCTAssertEqual(scans.count, 2)

        // A retry plays its first moment unraised, until the player says which sound it is.
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 0)
        player.playingAudio = PlayingAudio(stream: 1, layout: "stereo")
        matcher.update(player)
        XCTAssertEqual(player.gain, 3)
        player.playingAudio = PlayingAudio(stream: 1, layout: "7.1")
        matcher.update(player)
        XCTAssertEqual(player.gain, 0)
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo", stream: 2)
        matcher.update(player)
        XCTAssertEqual(player.gain, 0)
        XCTAssertEqual(scans.count, 3)

        // Nobody knows the next episode's peak yet.
        start("a/1:2", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 0)
    }

    func testTheNextEpisodeStartsAtItsSeriesAndKnownFilesAtTheirOwn() throws {
        let player = FakePlayer()
        var matcher = makeMatcher()
        for (file, loudness) in [("a/1:1", -14.0), ("a/1:2", -18)] {
            start(file, series: "1", matcher, player)
            player.play("stereo")
            matcher.update(player)
            try XCTUnwrap(scans.last).finish(loudness, 0)
            matcher.stop()
        }
        // As after a new launch.
        matcher = makeMatcher()
        start("a/1:3", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -2)
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -6)
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(scans.count, 2, "already measured")
        start("a/1:4", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -6, "as the episode played last")
        start("a/2:1", series: "2", matcher, player)
        XCTAssertEqual(player.gain, 0)

        matcher.forget()
        start("a/1:1", series: "1", makeMatcher(), player)
        XCTAssertEqual(player.gain, 0)
    }

    func testAnotherTrackIsMeasuredOnItsOwn() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        player.play("stereo", stream: 2)
        matcher.update(player)
        XCTAssertEqual(scans.map(\.cancelled), [true, false])
        try XCTUnwrap(scans.last).finish(-15, 0)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -5)
    }

    func testMeasurementsWithoutAPeakAreRepeatedOnlyForQuietVideos() throws {
        // As version 1.0 with TV Kit 0.4.1 saved them.
        defaults.set(Data(#"[{"key":"file:a/1:1#1:stereo","loudness":-14},{"key":"file:a/1:2#1:stereo","loudness":-28}]"#.utf8),
                     forKey: "playback.loudness")
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(player.gain, -6)
        XCTAssertEqual(scans.count, 0)
        start("a/1:2", series: "1", matcher, player)
        player.play("stereo")
        glide(matcher, player)
        XCTAssertEqual(player.gain, 0)
        try XCTUnwrap(scans.first).finish(-28, -12)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 8)
    }

    func testTurningItOffAndOnChangesThePlayingVideoAtOnce() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        matcher.setOn(false, on: player)
        XCTAssertEqual(scans.map(\.cancelled), [true])
        matcher.setOn(true, on: player)
        try XCTUnwrap(scans.last).finish(-14, 0)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -6)

        matcher.setOn(false, on: player)
        XCTAssertEqual(player.gain, 0)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 0)
        matcher.setOn(true, on: player)
        XCTAssertEqual(player.gain, -6)
        XCTAssertEqual(scans.count, 2)

        matcher.setOn(false, on: player)
        start("a/1:2", series: "1", matcher, player)
        matcher.setOn(true, on: player)
        XCTAssertEqual(player.gain, -6, "still loading")
        matcher.setOn(false, on: player)
        XCTAssertEqual(player.gain, 0)
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(player.gain, 0)
        XCTAssertEqual(scans.count, 2, "nothing is read while it is off")
    }

    func testExcerptsSpreadOverTheWholeFile() {
        let starts = LoudnessScan.starts(duration: 1440)
        XCTAssertEqual(starts.count, 24)
        XCTAssertGreaterThanOrEqual(starts[0], 72)
        XCTAssertLessThanOrEqual(starts[23] + 5, 1440 * 0.92)
        XCTAssertEqual(Set(zip(starts, starts.dropFirst()).map { ($1 - $0).rounded() }), [52])
        // Too short for all of them: no second is measured twice.
        let short = LoudnessScan.starts(duration: 60)
        XCTAssertEqual(short.count, 10)
        XCTAssertGreaterThanOrEqual(short[1] - short[0], 5)
        XCTAssertEqual(LoudnessScan.starts(duration: 3), [0])
    }

    func testPeaksAreReadFromTheOpeningToTheEnd() {
        let starts = LoudnessScan.peakStarts(duration: 1440)
        XCTAssertEqual(starts.count, 72)
        XCTAssertLessThan(starts[0], 20)
        XCTAssertGreaterThan(starts[71] + 5, 1420)
    }

    /// A 220 Hz tone from FFmpeg's `sine`, which its own `ebur128` filter reads as -22 LUFS.
    func testScanReadsAFile() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SEIKAI_FIXTURES"] else { throw XCTSkip("Needs clips") }
        for name in ["end.mp4", "end.mkv"] {
            let scan = LoudnessScan(file: .init(url: URL(fileURLWithPath: "\(folder)/\(name)")), stream: 1, layout: "stereo", duration: 120)
            scan.playbackHas(buffered: .infinity)
            let loudness = await withCheckedContinuation { done in scan.start { done.resume(returning: $0) } }
            XCTAssertEqual(try XCTUnwrap(loudness).integrated, -22, accuracy: 0.1)
            // -18 dBTP in mono, 3 dB less in each of two channels, and the margin for what excerpts miss.
            XCTAssertEqual(try XCTUnwrap(loudness?.peak), -17, accuracy: 0.3)
        }
    }

    private func makeMatcher() -> LoudnessMatcher {
        LoudnessMatcher(defaults: defaults) { [weak self] _, _, _ in
            let scan = FakeScan()
            self?.scans.append(scan)
            return scan
        }
    }

    private func glide(_ matcher: LoudnessMatcher, _ player: FakePlayer) {
        for _ in 0..<80 { matcher.update(player) }
    }

    private func start(_ file: String, series: String, _ matcher: LoudnessMatcher, _ player: FakePlayer) {
        player.positionConfirmed = false
        player.playingAudio = nil
        matcher.start(.init(file: file, series: series), file: .init(url: URL(string: "https://example.com/\(file)")!), on: player)
    }
}

@MainActor
private final class FakePlayer: MatchedPlayer {
    var isPaused = false
    var positionConfirmed = false
    var displayDuration = 1440.0
    var playingAudio: PlayingAudio?
    var bufferedSeconds = 30.0
    var gain = 0.0
    func setGain(_ gain: Double) { self.gain = gain }

    func play(_ layout: String, stream: Int = 1) {
        playingAudio = PlayingAudio(stream: stream, layout: layout)
        positionConfirmed = true
    }
}

private final class FakeScan: LoudnessScanning, @unchecked Sendable {
    private var completion: (@MainActor (VideoLoudness?) -> Void)?
    private(set) var cancelled = false
    func start(completion: @escaping @MainActor (VideoLoudness?) -> Void) { self.completion = completion }
    func playbackHas(buffered seconds: Double) {}
    func cancel() { cancelled = true }
    @MainActor func finish(_ loudness: Double, _ peak: Double?) { completion?(VideoLoudness(integrated: loudness, peak: peak)) }
}
