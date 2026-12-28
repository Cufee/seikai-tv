import Foundation
import TVPlayerKit

/// The audio track that is playing, and the mix it is heard in.
public struct PlayingAudio: Equatable, Sendable {
    /// Its index in the file.
    public let stream: Int
    /// By FFmpeg's name, such as "stereo" or "5.1".
    public let layout: String
}

/// What matching needs from a playback player.
@MainActor
public protocol MatchedPlayer: AnyObject {
    var isPaused: Bool { get }
    /// True once this load has actually played.
    var positionConfirmed: Bool { get }
    var displayDuration: Double { get }
    /// Nil until sound plays, and in engines whose sound can't be matched.
    var playingAudio: PlayingAudio? { get }
    /// How many seconds are ready to play. Infinite when there is nothing left to fetch.
    var bufferedSeconds: Double { get }
    /// Changes the sound by this many dB, on top of the system's volume. Kept across loads.
    func setGain(_ gain: Double)
}

/// Plays every video at the same loudness, with one fixed gain each.
///
/// Playback starts at the gain remembered for the file or its series, else at a guess. The file is measured
/// while it plays, and the gain glides there once.
@MainActor
final class LoudnessMatcher {
    /// What a series that was never measured is taken for: most play between -14 and -26 LUFS.
    static let guess = -20.0
    /// Half a dB a second, at four steps a second.
    private static let step = 0.125

    private var memory: LoudnessMemory
    private let makeScan: @MainActor (LoudnessScan.File, PlayingAudio, Double) -> any LoudnessScanning
    private var media: Media?
    private var file: LoudnessScan.File?
    private var audio: PlayingAudio?
    private var scan: (any LoudnessScanning)?
    private var gain = 0.0
    private var target = 0.0
    /// The track `target` was measured for. Its gain holds, also through a retry and in another mix.
    private var settled: Int?

    /// What a measurement is kept for.
    struct Media: Equatable {
        /// The same bytes on every Play, unlike a stream's address.
        let file: String
        let series: String
    }

    init(defaults: UserDefaults, makeScan: @escaping @MainActor (LoudnessScan.File, PlayingAudio, Double) -> any LoudnessScanning = {
        LoudnessScan(file: $0, stream: $1.stream, layout: $1.layout, duration: $2)
    }) {
        memory = LoudnessMemory(defaults: defaults)
        self.makeScan = makeScan
    }

    /// Call just before the player loads `file`.
    func start(_ media: Media, file: LoudnessScan.File, on player: any MatchedPlayer) {
        stopScan()
        self.file = file
        // A retry of the same file keeps its gain, also when that is still a guess.
        if media != self.media {
            self.media = media
            settled = nil
            target = PlaybackLoudness.gain(for: memory.latest(of: media) ?? Self.guess)
            gain = target
        }
        player.setGain(gain)
    }

    /// Call a few times a second during playback.
    func update(_ player: any MatchedPlayer) {
        if gain != target, !player.isPaused {
            gain += min(max(target - gain, -Self.step), Self.step)
            player.setGain(gain)
        }
        guard let media, let file, player.positionConfirmed, player.displayDuration > 0, let playing = player.playingAudio else { return }
        if playing.stream != audio?.stream {
            stopScan()
            audio = playing
            if playing.stream == settled {
                // Nothing to learn.
            } else if let known = memory.loudness(of: media, playing) {
                memory.save(known, of: media, playing)
                settle(known, playing)
            } else {
                let scan = makeScan(file, playing, player.displayDuration)
                self.scan = scan
                scan.start { [weak self] in self?.finish($0, media, playing) }
            }
        }
        scan?.playbackHas(buffered: player.bufferedSeconds)
    }

    /// Playback ended or is about to load again.
    func stop() {
        stopScan()
        file = nil
    }

    func forget() {
        stop()
        media = nil
        memory.clear()
    }

    private func stopScan() {
        scan?.cancel()
        scan = nil
        audio = nil
    }

    private func settle(_ loudness: Double, _ audio: PlayingAudio) {
        settled = audio.stream
        target = PlaybackLoudness.gain(for: loudness)
    }

    private func finish(_ loudness: Double?, _ media: Media, _ audio: PlayingAudio) {
        scan = nil
        guard let loudness else {
            playbackLog.info("loudness not measured, gain stays \(self.target, format: .fixed(precision: 1)) dB")
            return
        }
        memory.save(loudness, of: media, audio)
        settle(loudness, audio)
        playbackLog.info("loudness \(loudness, format: .fixed(precision: 1)) LUFS, gain \(self.gain, format: .fixed(precision: 1)) to \(self.target, format: .fixed(precision: 1)) dB")
    }
}

/// A measurement in progress.
protocol LoudnessScanning: Sendable {
    func start(completion: @escaping @MainActor (Double?) -> Void)
    func playbackHas(buffered seconds: Double)
    func cancel()
}

extension LoudnessScan: LoudnessScanning {}

/// The newest measurements, by file, track and mix, and by series.
private struct LoudnessMemory {
    private struct Entry: Codable { let key: String, loudness: Double }
    private static let key = "playback.loudness"
    private static let limit = 400

    private let defaults: UserDefaults
    private var entries: [Entry]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func loudness(of media: LoudnessMatcher.Media, _ audio: PlayingAudio) -> Double? {
        entries.last { $0.key == Self.fileKey(media, audio) }?.loudness
    }

    /// For the start, before the track is known.
    func latest(of media: LoudnessMatcher.Media) -> Double? {
        (entries.last { $0.key.hasPrefix(Self.fileKey(media)) } ?? entries.last { $0.key == Self.seriesKey(media) })?.loudness
    }

    mutating func save(_ loudness: Double, of media: LoudnessMatcher.Media, _ audio: PlayingAudio) {
        for key in [Self.fileKey(media, audio), Self.seriesKey(media)] {
            entries.removeAll { $0.key == key }
            entries.append(Entry(key: key, loudness: loudness))
        }
        entries.removeFirst(max(0, entries.count - Self.limit))
        defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }

    mutating func clear() {
        entries = []
        defaults.removeObject(forKey: Self.key)
    }

    private static func fileKey(_ media: LoudnessMatcher.Media) -> String { "file:\(media.file)#" }
    private static func fileKey(_ media: LoudnessMatcher.Media, _ audio: PlayingAudio) -> String {
        fileKey(media) + "\(audio.stream):\(audio.layout)"
    }
    private static func seriesKey(_ media: LoudnessMatcher.Media) -> String { "series:\(media.series)" }
}
