import Foundation
#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

/// One registration per mpv instance, kept alive until mpv_terminate_destroy returns.
/// mpv can see only a one-use random name, never a URL, header or reusable protocol
/// for opening arbitrary URLs with the current viewer's credentials.
final class MediaStream: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingURI: String?
    private var current: MediaRangeReader?

    var reader: MediaRangeReader? { lock.withLock { current } }

    func register(on mpv: OpaquePointer) -> Bool {
        mpv_stream_cb_add_ro(mpv, "mediabytes", Unmanaged.passUnretained(self).toOpaque(), openMedia) >= 0
    }

    func prepare(_ reader: MediaRangeReader) -> String {
        let uri = "mediabytes://\(UUID().uuidString)"
        lock.withLock {
            pendingURI = uri
            current = reader
        }
        return uri
    }

    fileprivate func open(_ uri: String) -> MediaRangeReader? {
        lock.withLock {
            guard uri == pendingURI else { return nil }
            pendingURI = nil
            return current
        }
    }

    func cancel() {
        let previous = lock.withLock {
            pendingURI = nil
            defer { current = nil }
            return current
        }
        previous?.cancel()
    }
}

// These C callbacks run on mpv threads. Never call mpv back or wait for the main actor.
private func openMedia(_ context: UnsafeMutableRawPointer?, _ uri: UnsafeMutablePointer<CChar>?,
                       _ info: UnsafeMutablePointer<mpv_stream_cb_info>?) -> Int32 {
    guard let context, let uri, let info,
          let reader = Unmanaged<MediaStream>.fromOpaque(context).takeUnretainedValue().open(String(cString: uri))
    else { return MPV_ERROR_LOADING_FAILED.rawValue }
    info.pointee.cookie = Unmanaged.passRetained(reader).toOpaque()
    info.pointee.read_fn = { cookie, bytes, count in
        guard let bytes, let count = Int(exactly: count) else { return -1 }
        return mediaReader(cookie).read(into: UnsafeMutableRawBufferPointer(start: bytes, count: count))
    }
    info.pointee.size_fn = { mediaReader($0).size() }
    info.pointee.seek_fn = { cookie, offset in
        let position = mediaReader(cookie).seek(to: offset)
        return position < 0 ? Int64(MPV_ERROR_GENERIC.rawValue) : position
    }
    info.pointee.cancel_fn = { mediaReader($0).cancel() }
    info.pointee.close_fn = { cookie in
        Unmanaged<MediaRangeReader>.fromOpaque(cookie!).takeRetainedValue().cancel()
    }
    return 0
}

private func mediaReader(_ cookie: UnsafeMutableRawPointer?) -> MediaRangeReader {
    Unmanaged<MediaRangeReader>.fromOpaque(cookie!).takeUnretainedValue()
}
