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
        XCTAssertEqual(player.gain, -3, "a guess of -20 LUFS")

        matcher.update(player)
        XCTAssertEqual(scans.count, 0, "nothing has played yet")
        player.play("stereo")
        matcher.update(player)
        try XCTUnwrap(scans.first).finish(-14)
        matcher.update(player)
        XCTAssertEqual(player.gain, -3.125)
        player.isPaused = true
        matcher.update(player)
        XCTAssertEqual(player.gain, -3.125)
        player.isPaused = false
        for _ in 0..<60 { matcher.update(player) }
        XCTAssertEqual(player.gain, -9)

        // The stream failed, and the same file loads again. The sound comes back in another mix.
        matcher.stop()
        player.positionConfirmed = false
        player.gain = 0
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -9)
        player.play("5.1")
        for _ in 0..<60 { matcher.update(player) }
        XCTAssertEqual(scans.count, 1)
        XCTAssertEqual(player.gain, -9)
    }

    func testAnOutputChangeKeepsTheGain() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        try XCTUnwrap(scans.first).finish(-14)
        player.play("5.1")
        for _ in 0..<60 { matcher.update(player) }
        XCTAssertEqual(scans.count, 1)
        XCTAssertEqual(player.gain, -9)
    }

    func testTheNextEpisodeStartsAtItsSeriesAndKnownFilesAtTheirOwn() throws {
        let player = FakePlayer()
        var matcher = makeMatcher()
        for (file, loudness) in [("a/1:1", -14.0), ("a/1:2", -18)] {
            start(file, series: "1", matcher, player)
            player.play("stereo")
            matcher.update(player)
            try XCTUnwrap(scans.last).finish(loudness)
            matcher.stop()
        }
        // As after a new launch.
        matcher = makeMatcher()
        start("a/1:3", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -5)
        start("a/1:1", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -9)
        player.play("stereo")
        matcher.update(player)
        XCTAssertEqual(scans.count, 2, "already measured")
        start("a/1:4", series: "1", matcher, player)
        XCTAssertEqual(player.gain, -9, "as the episode played last")
        start("a/2:1", series: "2", matcher, player)
        XCTAssertEqual(player.gain, -3)

        matcher.forget()
        start("a/1:1", series: "1", makeMatcher(), player)
        XCTAssertEqual(player.gain, -3)
    }

    func testAnotherTrackIsMeasuredOnItsOwn() throws {
        let matcher = makeMatcher(), player = FakePlayer()
        start("a/1:1", series: "1", matcher, player)
        player.play("stereo")
        matcher.update(player)
        player.play("stereo", stream: 2)
        matcher.update(player)
        XCTAssertEqual(scans.map(\.cancelled), [true, false])
        try XCTUnwrap(scans.last).finish(-30)
        for _ in 0..<60 { matcher.update(player) }
        XCTAssertEqual(player.gain, 0, "quiet videos aren't raised")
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

    /// A 220 Hz tone from FFmpeg's `sine`, which its own `ebur128` filter reads as -22 LUFS.
    func testScanReadsAFile() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SEIKAI_FIXTURES"] else { throw XCTSkip("Needs clips") }
        for name in ["end.mp4", "end.mkv"] {
            let scan = LoudnessScan(file: .init(url: URL(fileURLWithPath: "\(folder)/\(name)")), stream: 1, layout: "stereo", duration: 120)
            scan.playbackHas(buffered: .infinity)
            let loudness = await withCheckedContinuation { done in scan.start { done.resume(returning: $0) } }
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

    private func start(_ file: String, series: String, _ matcher: LoudnessMatcher, _ player: FakePlayer) {
        player.positionConfirmed = false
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
    private var completion: (@MainActor (Double?) -> Void)?
    private(set) var cancelled = false
    func start(completion: @escaping @MainActor (Double?) -> Void) { self.completion = completion }
    func playbackHas(buffered seconds: Double) {}
    func cancel() { cancelled = true }
    @MainActor func finish(_ loudness: Double?) { completion?(loudness) }
}
