import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample
import TVPlayerKit

/// Measures a file's loudness from excerpts read beside playback, in the mix the viewer hears.
///
/// Reads only while playback has plenty buffered, and drops its request when the buffer runs low.
final class LoudnessScan: @unchecked Sendable {
    struct File: Sendable {
        let url: URL
        var headers: [String: String] = [:]
        var length: Int64?
        var etag: String?
    }

    /// 24 excerpts of 5 s came within 2 dB of the whole film in simulations with six films; half as many, twice
    /// as long, were off by up to 4 dB, and the first five minutes alone by up to 9 dB.
    private static let count = 24
    private static let seconds = 5.0
    /// Excerpts miss a video's highest peak. With one every 20 s, simulations with 16 films missed it by less than
    /// 4 dB in 97% of tries, and never by the 5 dB that would clip.
    private static let peakSpacing = 20.0, peakMargin = 4.0
    /// Seconds playback must have buffered for the scan to start an excerpt, and to keep its request.
    private static let enough = 20.0, low = 10.0

    private let file: File
    private let stream: Int
    private let layout: String
    private let duration: Double
    private let condition = NSCondition()
    private var buffered = 0.0
    private var cancelled = false
    private var reader: MediaRangeReader?
    private var source: ExcerptSource?

    /// - Parameters:
    ///   - stream: The audio track's index in the file.
    ///   - layout: The channel layout playback mixes it to, by FFmpeg's name.
    init(file: File, stream: Int, layout: String, duration: Double) {
        self.file = file
        self.stream = stream
        self.layout = layout
        self.duration = duration
    }

    /// Evenly spread, without the opening seconds and the credits' end.
    static func starts(duration: Double) -> [Double] {
        let first = duration * 0.05, span = duration * 0.87
        guard span > seconds else { return [0] }
        let count = min(count, Int(span / seconds))
        return (0..<count).map { first + span * (Double($0) + 0.5) / Double(count) - seconds / 2 }
    }

    /// More excerpts for a video that may be raised, over all of it: openings and endings are often the loudest.
    static func peakStarts(duration: Double) -> [Double] {
        let count = max(1, Int(max(Double(count), duration / peakSpacing)))
        return (0..<count).map { max(0, duration * (Double($0) + 0.5) / Double(count) - seconds / 2) }
    }

    /// Calls back with nil when the file can't be measured. Never after `cancel()`.
    func start(completion: @escaping @MainActor (VideoLoudness?) -> Void) {
        DispatchQueue(label: "seikai.loudness", qos: .utility).async { [self] in
            let loudness = measure()
            Task { @MainActor in
                if !condition.withLock({ cancelled }) { completion(loudness) }
            }
        }
    }

    func cancel() {
        condition.withLock {
            cancelled = true
            reader?.cancel()
            condition.broadcast()
        }
    }

    /// How many seconds playback has ready.
    func playbackHas(buffered seconds: Double) {
        condition.withLock {
            buffered = seconds
            if seconds < Self.low { reader?.cancel() }
            condition.broadcast()
        }
    }

    private func waitForPlayback() -> Bool {
        condition.withLock {
            while !cancelled, buffered < Self.enough { condition.wait() }
            return !cancelled
        }
    }

    private func measure() -> VideoLoudness? {
        var meter: LoudnessMeter?
        let first = Self.starts(duration: duration)
        var starts = first
        var integrated: Double?
        var next = 0
        // Tries that got nowhere. A seek by the viewer also ends one, since playback then needs the connection.
        var failures = 0
        while failures < 3, source?.isOverLimit != true {
            guard waitForPlayback() else { return nil }
            let before = next
            defer { failures = next > before ? 0 : failures + 1 }
            let audio = open()
            defer { condition.withLock { reader?.cancel(); reader = nil } }
            guard let audio else { continue }
            while next < starts.count, waitForPlayback() {
                // Keeps what earlier excerpts gave when this one breaks off.
                var measured = meter
                guard audio.read(from: starts[next], seconds: Self.seconds, into: &measured) else { break }
                measured?.endExcerpt()
                meter = measured
                next += 1
                // The rest is only for the peak: it would count the opening and the ending too much.
                if next == first.count { integrated = meter?.integrated }
                guard let integrated else { continue }
                var loudness = VideoLoudness(integrated: integrated, peak: meter?.truePeak.map { $0 + Self.peakMargin })
                // Less than 1 dB isn't worth the reading.
                if loudness.gain < 1 {
                    loudness.peak = max(loudness.peak ?? 0, PlaybackLoudness.ceiling)
                    return loudness
                }
                if next > first.count, next == starts.count { return loudness }
                if starts.count == first.count { starts += Self.peakStarts(duration: duration) }
            }
            if next == starts.count { return nil }
        }
        return integrated.map { VideoLoudness(integrated: $0) }
    }

    private func open() -> AudioExcerpts? {
        guard !file.url.isFileURL else { return AudioExcerpts(path: file.url.path, source: nil, stream: stream, layout: layout) }
        guard let reader = MediaRangeReader(url: file.url, headers: file.headers, length: file.length, etag: file.etag,
                                             growsRanges: false, onFailure: { _ in })
        else { return nil }
        condition.withLock {
            self.reader = reader
            if cancelled { reader.cancel() }
        }
        let excerpt = duration > 0 ? Double(file.length ?? 0) / duration * Self.seconds : 0
        source = ExcerptSource(reader: reader, limit: ExcerptSource.base + Int(excerpt * 4))
        return AudioExcerpts(path: nil, source: source, stream: stream, layout: layout)
    }
}

/// The file's bytes, up to a limit. FFmpeg opens a file by reading the fonts attached to it, and looks for a time
/// in one without an index by reading everything before it.
private final class ExcerptSource {
    static let base = 64 << 20
    let reader: MediaRangeReader
    private let limit: Int
    private var left: Int

    init(reader: MediaRangeReader, limit: Int) {
        self.reader = reader
        self.limit = limit
        left = Self.base
    }

    var isOverLimit: Bool { left <= 0 }
    func startExcerpt() { left = limit }

    func read(into bytes: UnsafeMutableRawBufferPointer) -> Int64 {
        guard left > 0 else { return -1 }
        let count = reader.read(into: bytes)
        left -= Int(max(0, count))
        return count
    }
}

/// One audio track of a file, decoded and mixed as mpv does it.
private final class AudioExcerpts {
    private var format: UnsafeMutablePointer<AVFormatContext>?
    private var io: UnsafeMutablePointer<AVIOContext>?
    private var decoder: UnsafeMutablePointer<AVCodecContext>?
    private var mixer: OpaquePointer?
    private var packet = av_packet_alloc()
    private var frame = av_frame_alloc()
    private var output = AVChannelLayout()
    private let source: ExcerptSource?
    private let stream: Int32
    /// The stream that seeks go by. A Matroska index usually covers only the video.
    private var indexed: Int32
    /// When the file's sound starts, which players show as zero.
    private var origin: Double?
    private var mixerInput: (format: Int32, rate: Int32, channels: Int32) = (0, 0, 0)
    private var rate: Int32 = 0

    init?(path: String?, source: ExcerptSource?, stream: Int, layout: String) {
        self.source = source
        self.stream = Int32(stream)
        indexed = Int32(stream)
        format = avformat_alloc_context()
        if let source {
            let size: Int32 = 64 << 10
            io = avio_alloc_context(av_malloc(Int(size)).assumingMemoryBound(to: UInt8.self), size, 0,
                                    Unmanaged.passUnretained(source).toOpaque(), readBytes, nil, seekBytes)
            format?.pointee.pb = io
        }
        guard avformat_open_input(&format, path, nil, nil) == 0, let format else { return nil }
        if format.pointee.ctx_flags & AVFMTCTX_NOHEADER != 0 { avformat_find_stream_info(format, nil) }
        guard stream >= 0, stream < Int(format.pointee.nb_streams), let track = format.pointee.streams[stream],
              track.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
              let codec = avcodec_find_decoder(track.pointee.codecpar.pointee.codec_id),
              let decoder = avcodec_alloc_context3(codec) else { return nil }
        self.decoder = decoder
        let isMatroska = strncmp(format.pointee.iformat.pointee.name, "matroska", 8) == 0
        for i in 0..<Int(format.pointee.nb_streams) {
            guard let other = format.pointee.streams[i] else { continue }
            if i != stream { other.pointee.discard = AVDISCARD_ALL }
            if isMatroska, indexed == self.stream, other.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
               other.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 { indexed = Int32(i) }
        }
        avcodec_parameters_to_context(decoder, track.pointee.codecpar)
        decoder.pointee.pkt_timebase = track.pointee.time_base
        // mpv turns off Dolby Digital's range compression, which FFmpeg applies by default.
        var options: OpaquePointer?
        av_dict_set(&options, "drc_scale", "0", 0)
        defer { av_dict_free(&options) }
        guard avcodec_open2(decoder, codec, &options) == 0 else { return nil }
        if !Self.layoutNames(layout).contains(where: { av_channel_layout_from_string(&output, $0) == 0 }) { av_channel_layout_default(&output, 2) }
    }

    deinit {
        swr_free(&mixer)
        avcodec_free_context(&decoder)
        avformat_close_input(&format)
        if io != nil {
            av_free(io?.pointee.buffer)
            avio_context_free(&io)
        }
        av_packet_free(&packet)
        av_frame_free(&frame)
        av_channel_layout_uninit(&output)
    }

    /// mpv names some layouts its own way, such as "7.1(rear)" and "fl-fr-lfe".
    private static func layoutNames(_ name: String) -> [String] {
        [name, String(name.prefix { $0 != "(" }), name.uppercased().replacing("-", with: "+")]
    }

    /// False when reading failed. An excerpt past the end of the file is empty.
    func read(from start: Double, seconds: Double, into meter: inout LoudnessMeter?) -> Bool {
        guard let format, let decoder, let packet, let frame, let track = format.pointee.streams[Int(stream)],
              let index = format.pointee.streams[Int(indexed)] else { return false }
        if origin == nil {
            guard let first = firstTime(track) else { return false }
            origin = first
        }
        let start = start + (origin ?? 0)
        source?.startExcerpt()
        let base = av_q2d(index.pointee.time_base)
        guard av_seek_frame(format, indexed, Int64(start / base), AVSEEK_FLAG_BACKWARD) >= 0 else { return false }
        avcodec_flush_buffers(decoder)
        let timeBase = av_q2d(track.pointee.time_base)
        var clean: Double?
        while true {
            let status = av_read_frame(format, packet)
            if status == AVERROR_EOF { return source?.reader.failure == nil }
            guard status == 0 else { return false }
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == stream else { continue }
            // A damaged packet costs a moment of sound, not the measurement.
            guard avcodec_send_packet(decoder, packet) == 0 else { continue }
            while avcodec_receive_frame(decoder, frame) == 0 {
                let time = Double(frame.pointee.best_effort_timestamp) * timeBase
                if time >= start + seconds { return true }
                // A decoder needs a moment of sound after a seek; until then its output can peak too high.
                if clean == nil { clean = time + 0.1 }
                if time >= max(start, clean ?? 0) { mix(frame, into: &meter) }
            }
        }
    }

    private func firstTime(_ track: UnsafeMutablePointer<AVStream>) -> Double? {
        while av_read_frame(format, packet) == 0 {
            defer { av_packet_unref(packet) }
            if let packet, packet.pointee.stream_index == stream { return Double(packet.pointee.pts) * av_q2d(track.pointee.time_base) }
        }
        return nil
    }

    private func mix(_ frame: UnsafeMutablePointer<AVFrame>, into meter: inout LoudnessMeter?) {
        let input = (frame.pointee.format, frame.pointee.sample_rate, frame.pointee.ch_layout.nb_channels)
        if rate == 0 { rate = input.1 }
        if mixer == nil || input != mixerInput {
            swr_free(&mixer)
            guard swr_alloc_set_opts2(&mixer, &output, AV_SAMPLE_FMT_FLT, rate, &frame.pointee.ch_layout,
                                      AVSampleFormat(rawValue: input.0), input.1, 0, nil) == 0, swr_init(mixer) == 0 else {
                swr_free(&mixer)
                return
            }
            mixerInput = input
        }
        let channels = Int(output.nb_channels)
        let room = Int(swr_get_out_samples(mixer, frame.pointee.nb_samples))
        var samples = [Float](repeating: 0, count: room * channels)
        let count = samples.withUnsafeMutableBytes { bytes in
            var out: UnsafeMutablePointer<UInt8>? = bytes.bindMemory(to: UInt8.self).baseAddress
            return withUnsafePointer(to: frame.pointee.extended_data) { data in
                data.pointee!.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: Int(input.2)) {
                    swr_convert(mixer, &out, Int32(room), $0, frame.pointee.nb_samples)
                }
            }
        }
        guard count > 0 else { return }
        if meter == nil { meter = LoudnessMeter(sampleRate: Double(rate), channels: meterChannels) }
        samples.withUnsafeBufferPointer { meter?.add(UnsafeBufferPointer(rebasing: $0[..<(Int(count) * channels)])) }
    }

    private var meterChannels: [LoudnessMeter.Channel] {
        let channels = (0..<UInt32(output.nb_channels)).map { av_channel_layout_channel_from_index(&output, $0) }
        let hasSides = channels.contains(AV_CHAN_SIDE_LEFT)
        return channels.map {
            switch $0 {
            case AV_CHAN_LOW_FREQUENCY, AV_CHAN_LOW_FREQUENCY_2: .lowFrequency
            case AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT: .surround
            case AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT: hasSides ? .front : .surround
            // macOS plays a mono file at full level from two speakers.
            default: channels.count == 1 ? .both : .front
            }
        }
    }
}

/// FFmpeg's macros for these don't reach Swift.
private let AVERROR_EOF: Int32 = -0x20464F45
private let AVERROR_EIO = -EIO

private func readBytes(_ source: UnsafeMutableRawPointer?, _ bytes: UnsafeMutablePointer<UInt8>?, _ count: Int32) -> Int32 {
    let source = Unmanaged<ExcerptSource>.fromOpaque(source!).takeUnretainedValue()
    let read = source.read(into: UnsafeMutableRawBufferPointer(start: bytes, count: Int(count)))
    return read > 0 ? Int32(read) : read == 0 ? AVERROR_EOF : AVERROR_EIO
}

private func seekBytes(_ source: UnsafeMutableRawPointer?, _ offset: Int64, _ whence: Int32) -> Int64 {
    let reader = Unmanaged<ExcerptSource>.fromOpaque(source!).takeUnretainedValue().reader
    if whence & AVSEEK_SIZE != 0 { return reader.size() }
    guard whence & ~AVSEEK_FORCE == SEEK_SET else { return Int64(AVERROR_EIO) }
    let position = reader.seek(to: offset)
    return position < 0 ? Int64(AVERROR_EIO) : position
}
