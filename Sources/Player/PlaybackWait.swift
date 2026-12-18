import Foundation

public enum StreamActivity: String, Sendable {
    case loadingEpisodes = "Loading episodes"
    case findingRelease = "Finding releases"
    case preparing = "Preparing video"
}

extension PlaybackWaitStatus {
    static func starting(_ activity: StreamActivity, isOpeningVideo: Bool) -> PlaybackWaitStatus {
        PlaybackWaitStatus(title: isOpeningVideo ? "Opening video" : activity.rawValue, detail: nil)
    }

    static func buffering(_ activity: StreamActivity, cachePercent: Int?) -> PlaybackWaitStatus {
        let percent = cachePercent.flatMap { (1...99).contains($0) ? "\($0)%" : nil }
        return PlaybackWaitStatus(title: "Buffering", detail: percent)
    }
}
