import AppKit
import CoreMedia
import SwiftUI

// The AppKit types behind the names shared code uses. `Platform/tvOS` maps the same names to UIKit.

public typealias PlatformView = NSView
public typealias PlatformImage = NSImage
public typealias PlatformFont = NSFont

/// The frame rate and dynamic range of the loaded video. tvOS hands this to "Match Content"; the Mac
/// keeps the display's mode (switching it blanks the TV for seconds), so nothing reads it here.
public final class DisplayCriteria: @unchecked Sendable {
    public let refreshRate: Float
    public let formatDescription: CMFormatDescription

    public init(refreshRate: Float, formatDescription: CMFormatDescription) {
        self.refreshRate = refreshRate
        self.formatDescription = formatDescription
    }
}

extension PlatformImage {
    static func decoded(_ cgImage: CGImage) -> PlatformImage {
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// Memory the decoded bitmap takes, for the image cache's budget. Images are decoded 1:1.
    nonisolated var decodedByteCount: Int { Int(size.width * size.height * 4) }
}

extension Image {
    init(platformImage: PlatformImage) { self.init(nsImage: platformImage) }
}

/// Points to pixels on the main screen, for sizing the video surface before it is on screen.
@MainActor
enum PlatformScreen {
    static var bounds: CGRect { NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080) }
    static var scale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }
    /// What libmpv tells the server it is.
    static let userAgent = "Seikai/1.0 (Mac; macOS)"
}
