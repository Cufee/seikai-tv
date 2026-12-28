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

/// How loud a video is, in LUFS and dBTP.
struct VideoLoudness: Codable, Equatable, Sendable {
    let integrated: Double
    /// Never too low. Nil when unknown.
    var peak: Double?

    var gain: Double { PlaybackLoudness.gain(for: integrated, peak: peak) }
    /// Whether a peak could raise it.
    var needsPeak: Bool { peak == nil && integrated < PlaybackLoudness.target }
}

/// Plays every video at a similar volume, with one fixed gain each.
///
/// Playback starts at the gain remembered for the file, else at the one its series was turned down by. A file that
/// was never measured is measured while it plays, and the gain glides there once.
@MainActor
final class LoudnessMatcher {
    /// Half a dB a second, at four steps a second.
    private static let step = 0.125

    private(set) var isOn: Bool
    private var memory: LoudnessMemory
    private let makeScan: @MainActor (LoudnessScan.File, PlayingAudio, Double) -> any LoudnessScanning
    private var media: Media?
    private var file: LoudnessScan.File?
    private var audio: PlayingAudio?
    private var scan: (any LoudnessScanning)?
    private var needsScan = false
    private var gain = 0.0
    private var target = 0.0
    /// The track `target` was measured for.
    private var settled: Int?

    /// What a measurement is kept for.
    struct Media: Equatable {
        /// The same bytes on every Play, unlike a stream's address.
        let file: String
        let series: String
    }

    init(defaults: UserDefaults, isOn: Bool = true,
         makeScan: @escaping @MainActor (LoudnessScan.File, PlayingAudio, Double) -> any LoudnessScanning = {
             LoudnessScan(file: $0, stream: $1.stream, layout: $1.layout, duration: $2)
         }) {
        memory = LoudnessMemory(defaults: defaults)
        self.isOn = isOn
        self.makeScan = makeScan
    }

    /// Off plays the original sound. A video that is playing changes at once.
    func setOn(_ isOn: Bool, on player: any MatchedPlayer) {
        guard isOn != self.isOn else { return }
        self.isOn = isOn
        stopScan()
        resetGain()
        guard media != nil else { return }
        update(player)
        if player.playingAudio != nil { gain = target }
        player.setGain(gain)
    }

    /// Call just before the player loads `file`.
    func start(_ media: Media, file: LoudnessScan.File, on player: any MatchedPlayer) {
        stopScan()
        self.file = file
        // A retry of the same file keeps its gain.
        if media != self.media {
            self.media = media
            resetGain()
        }
        gain = min(gain, 0)
        player.setGain(gain)
    }

    /// Call a few times a second during playback.
    func update(_ player: any MatchedPlayer) {
        guard isOn, let media, let file, let playing = player.playingAudio else { return }
        if playing != audio {
            stopScan()
            audio = playing
            let known = memory.loudness(of: media, playing)
            // A raise is safe only for the sound whose peak allowed it: another track or mix can peak higher.
            let ceiling = max(0, known?.gain ?? 0)
            target = min(target, ceiling)
            // A video that was turned down keeps its gain, also through a retry and in another mix.
            if playing.stream != settled || target >= 0 {
                if let known {
                    memory.save(known, of: media, playing)
                    settle(known, playing)
                }
                needsScan = known?.needsPeak ?? true
            }
            // As the sound starts, the gain needs no glide.
            gain = player.positionConfirmed ? min(gain, ceiling) : target
            player.setGain(gain)
        } else if gain != target, !player.isPaused {
            gain += min(max(target - gain, -Self.step), Self.step)
            player.setGain(gain)
        }
        if needsScan, player.positionConfirmed, player.displayDuration > 0 {
            needsScan = false
            let scan = makeScan(file, playing, player.displayDuration)
            self.scan = scan
            scan.start { [weak self] in self?.finish($0, media, playing) }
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
        needsScan = false
        audio = nil
    }

    private func resetGain() {
        settled = nil
        target = isOn ? media.map(memory.startGain) ?? 0 : 0
        // A raise waits until the track and mix are known.
        gain = min(target, 0)
    }

    private func settle(_ loudness: VideoLoudness, _ audio: PlayingAudio) {
        settled = audio.stream
        target = loudness.gain
    }

    private func finish(_ loudness: VideoLoudness?, _ media: Media, _ audio: PlayingAudio) {
        scan = nil
        guard let loudness else {
            playbackLog.info("loudness not measured, gain stays \(self.target, format: .fixed(precision: 1)) dB")
            return
        }
        memory.save(loudness, of: media, audio)
        settle(loudness, audio)
        playbackLog.info("loudness \(loudness.integrated, format: .fixed(precision: 1)) LUFS, peak \(loudness.peak ?? .nan, format: .fixed(precision: 1)) dBTP, gain \(self.gain, format: .fixed(precision: 1)) to \(self.target, format: .fixed(precision: 1)) dB")
    }
}

/// A measurement in progress.
protocol LoudnessScanning: Sendable {
    func start(completion: @escaping @MainActor (VideoLoudness?) -> Void)
    func playbackHas(buffered seconds: Double)
    func cancel()
}

extension LoudnessScan: LoudnessScanning {}

/// The newest measurements, by file, track and mix, and by series.
private struct LoudnessMemory {
    private struct Entry: Codable {
        let key: String, loudness: Double
        var peak: Double?
        var value: VideoLoudness { VideoLoudness(integrated: loudness, peak: peak) }
    }
    private static let key = "playback.loudness"
    private static let limit = 400

    private let defaults: UserDefaults
    private var entries: [Entry]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func loudness(of media: LoudnessMatcher.Media, _ audio: PlayingAudio) -> VideoLoudness? {
        entries.last { $0.key == Self.fileKey(media, audio) }?.value
    }

    /// Before the track is known. A series doesn't tell a new episode's peak, so it can't raise one.
    func startGain(of media: LoudnessMatcher.Media) -> Double {
        if let file = entries.last(where: { $0.key.hasPrefix(Self.fileKey(media)) }) { return file.value.gain }
        return min(0, entries.last { $0.key == Self.seriesKey(media) }?.value.gain ?? 0)
    }

    mutating func save(_ loudness: VideoLoudness, of media: LoudnessMatcher.Media, _ audio: PlayingAudio) {
        for key in [Self.fileKey(media, audio), Self.seriesKey(media)] {
            entries.removeAll { $0.key == key }
            entries.append(Entry(key: key, loudness: loudness.integrated, peak: loudness.peak))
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
