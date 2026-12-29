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

    func testTheGainFollowsTheEstimateThenTheMeasurement() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 0)

        matcher.update(player)
        XCTAssertEqual(scans.count, 0, "nothing has played yet")
        player.play("stereo")
        matcher.update(player)
        try XCTUnwrap(scans.first).estimate(-29)
        matcher.update(player)
        XCTAssertEqual(player.gain, 0.75)
        player.isPaused = true
        matcher.update(player)
        XCTAssertEqual(player.gain, 0.75)
        player.isPaused = false
        glide(matcher, player)
        XCTAssertEqual(player.gain, 9)
        scans[0].finish(-27.7)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 7.7, accuracy: 0.001)

        // The stream failed, and the same file loads again.
        matcher.stop()
        player.gain = 0
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 7.7, accuracy: 0.001)
        player.play("stereo")
        glide(matcher, player)
        XCTAssertEqual(player.gain, 7.7, accuracy: 0.001)
        XCTAssertEqual(scans.count, 1)
    }

    func testARetryBeforeTheMeasurementEndedKeepsTheEstimateAndMeasuresAgain() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        try XCTUnwrap(scans.first).estimate(-14)
        glide(matcher, player)
        matcher.stop()
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -6)
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(scans.count, 2)
        scans[1].finish(nil)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -6)
    }

    func testTheNextEpisodeStartsAtItsSeriesAndKnownFilesAtTheirOwn() throws {
        let player = FakePlayer()
        var matcher = makeMatcher()
        for (file, loudness) in [("a/1:1", -14.0), ("a/1:2", -26)] {
            start(file, series: "1", matcher, player)
            player.play("stereo")
            matcher.update(player)
            try XCTUnwrap(scans.last).finish(loudness)
            matcher.stop()
        }
        // As after a new launch.
        matcher = makeMatcher()
        start("a/1:3", series: "1", matcher, player)
        XCTAssertEqual(player.gain, 6)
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

    func testEveryTrackAndMixIsMeasuredOnItsOwn() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("5.1")
        matcher.update(player)
        player.play("5.1", stream: 2)
        matcher.update(player)
        XCTAssertEqual(scans.map(\.cancelled), [true, false])
        scans[1].finish(-15)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -5)

        // Headphones: the last gain stays until the stereo mix is measured.
        player.play("stereo", stream: 2)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -5)
        scans[2].finish(-21)
        glide(matcher, player)
        XCTAssertEqual(player.gain, 1)
        player.play("5.1", stream: 2)
        glide(matcher, player)
        XCTAssertEqual(player.gain, -5)
        XCTAssertEqual(scans.count, 3)

        // The file loads again: the gain is that of the sound that comes, before any of it plays.
        start("a/1:1", series: "1", matcher, player)
        player.playingAudio = PlayingAudio(stream: 2, layout: "stereo")
        matcher.update(player)
        XCTAssertEqual(player.gain, 1)
    }

    func testMeasurementsOfEarlierVersionsCount() {
        defaults.set(Data(#"[{"key":"file:a/1:1#1:stereo","loudness":-14},{"key":"file:a/1:2#1:stereo","loudness":-28,"peak":-3}]"#.utf8),
                     forKey: "playback.loudness")
        let matcher = makeMatcher(), player = FakePlayer()
        for (file, gain) in [("a/1:1", -6.0), ("a/1:2", 8)] {
            start(file, series: "1", matcher, player)
            player.play("stereo")
            matcher.update(player)
            XCTAssertEqual(player.gain, gain)
        }
        XCTAssertEqual(scans.count, 0)
    }

    func testTurningItOffAndOnChangesThePlayingVideoAtOnce() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        matcher.setOn(false, on: player)
        XCTAssertEqual(scans.map(\.cancelled), [true])
        matcher.setOn(true, on: player)
        try XCTUnwrap(scans.last).finish(-14)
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
        let groups = LoudnessScan.starts(duration: 1440)
        let starts = groups.joined().sorted()
        XCTAssertEqual(starts.count, 24)
        XCTAssertGreaterThanOrEqual(starts[0], 72)
        XCTAssertLessThanOrEqual(starts[23] + 5, 1440 * 0.92)
        XCTAssertEqual(Set(zip(starts, starts.dropFirst()).map { ($1 - $0).rounded() }), [52])
        // The first estimate already hears all of the file.
        XCTAssertEqual(groups.map(\.count), [4, 4, 16])
        XCTAssertEqual(Set(zip(groups[0], groups[0].dropFirst()).map { ($1 - $0).rounded() }), [313])
        // Too short for all of them: no second is measured twice.
        let short = LoudnessScan.starts(duration: 60)
        XCTAssertEqual(short.map(\.count), [10])
        XCTAssertGreaterThanOrEqual(short[0][1] - short[0][0], 5)
        XCTAssertEqual(LoudnessScan.starts(duration: 3), [[0]])
    }

    /// A 220 Hz tone from FFmpeg's `sine`, which its own `ebur128` filter reads as -22 LUFS.
    func testScanReadsAFile() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SEIKAI_FIXTURES"] else { throw XCTSkip("Needs clips") }
        for name in ["end.mp4", "end.mkv"] {
            let scan = LoudnessScan(file: .init(url: URL(fileURLWithPath: "\(folder)/\(name)")), stream: 1, layout: "stereo", duration: 140)
            scan.playbackHas(buffered: .infinity)
            var early: Double?
            let loudness = await withCheckedContinuation { done in
                scan.start { early = early ?? $0 } completion: { done.resume(returning: $0) }
            }
            XCTAssertEqual(try XCTUnwrap(early), -22, accuracy: 0.1)
            XCTAssertEqual(try XCTUnwrap(loudness), -22, accuracy: 0.1)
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
    private var onEstimate: (@MainActor (Double) -> Void)?
    private var completion: (@MainActor (Double?) -> Void)?
    private(set) var cancelled = false
    func start(estimate: @escaping @MainActor (Double) -> Void, completion: @escaping @MainActor (Double?) -> Void) {
        onEstimate = estimate
        self.completion = completion
    }
    func playbackHas(buffered seconds: Double) {}
    func cancel() { cancelled = true }
    @MainActor func estimate(_ loudness: Double) { onEstimate?(loudness) }
    @MainActor func finish(_ loudness: Double?) { completion?(loudness) }
}
