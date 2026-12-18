// Render the web app's seikai.svg for tvOS parallax, Top Shelf and the Mac Dock.
// Usage: swift Scripts/generate_app_icon.swift   (from the repository root)
import AppKit
import CoreGraphics
import CoreText
import Foundation

let mark = NSImage(contentsOfFile: "Sources/Resources/Brand.xcassets/SeikaiMark.imageset/seikai.svg")!
let root = URL(fileURLWithPath: "Sources/Resources/Assets.xcassets", isDirectory: true)
let brand = root.appendingPathComponent("App Icon & Top Shelf Image.brandassets", isDirectory: true)
let info: [String: Any] = ["author": "xcode", "version": 1]
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func writeJSON(_ object: [String: Any], to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url)
}

func render(width: Int, height: Int, opaque: Bool, _ draw: (CGContext, CGSize) -> Void) -> Data {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: sRGB, bitmapInfo: alpha.rawValue)!
    draw(ctx, CGSize(width: width, height: height))
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

/// Seikai's charcoal canvas and cool spotlight.
func drawBackground(_ ctx: CGContext, _ size: CGSize) {
    let colors = [
        CGColor(srgbRed: 57/255, green: 65/255, blue: 74/255, alpha: 1),
        CGColor(srgbRed: 28/255, green: 32/255, blue: 37/255, alpha: 1),
        CGColor(srgbRed: 16/255, green: 17/255, blue: 18/255, alpha: 1),
    ] as CFArray
    let gradient = CGGradient(colorsSpace: sRGB, colors: colors, locations: [0, 0.55, 1])!
    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.92)
    let radius = size.height * 1.18
    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                           options: [.drawsAfterEndLocation])
}

func drawMark(_ ctx: CGContext, in frame: CGRect) {
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    mark.draw(in: frame)
    NSGraphicsContext.restoreGraphicsState()
}

func centeredMark(_ size: CGSize) -> CGRect {
    let side = size.height * 0.64
    return CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
}

func writeImageSet(_ dir: URL, name: String, base: (Int, Int), scales: [Int], opaque: Bool,
                   draw: @escaping (CGContext, CGSize) -> Void) throws {
    var images: [[String: Any]] = []
    for scale in scales {
        let file = scale == 1 ? "\(name).png" : "\(name)@\(scale)x.png"
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try render(width: base.0 * scale, height: base.1 * scale, opaque: opaque, draw).write(to: dir.appendingPathComponent(file))
        images.append(["idiom": "tv", "filename": file, "scale": "\(scale)x"])
    }
    try writeJSON(["images": images, "info": info], to: dir.appendingPathComponent("Contents.json"))
}

func writeStack(_ name: String, base: (Int, Int), scales: [Int]) throws {
    let stack = brand.appendingPathComponent("\(name).imagestack", isDirectory: true)
    let layers = ["Front", "Middle", "Back"]
    try writeJSON(["info": info, "layers": layers.map { ["filename": "\($0).imagestacklayer"] }],
                  to: stack.appendingPathComponent("Contents.json"))
    for layer in layers {
        let layerDir = stack.appendingPathComponent("\(layer).imagestacklayer", isDirectory: true)
        try writeJSON(["info": info], to: layerDir.appendingPathComponent("Contents.json"))
        try writeImageSet(layerDir.appendingPathComponent("Content.imageset", isDirectory: true),
                          name: layer.lowercased(), base: base, scales: scales, opaque: layer == "Back") { ctx, size in
            switch layer {
            case "Back": drawBackground(ctx, size)
            case "Middle":
                // Move the soft shadow independently, never the waves within the mark.
                let center = CGPoint(x: size.width / 2, y: size.height * 0.43)
                let colors = [CGColor(gray: 0, alpha: 0.52), CGColor(gray: 0, alpha: 0)] as CFArray
                let shade = CGGradient(colorsSpace: sRGB, colors: colors, locations: [0, 1])!
                ctx.drawRadialGradient(shade, startCenter: center, startRadius: 0, endCenter: center,
                                       endRadius: size.height * 0.42, options: [])
            default: drawMark(ctx, in: centeredMark(size))
            }
        }
    }
}

func drawTopShelf(_ ctx: CGContext, _ size: CGSize) {
    drawBackground(ctx, size)
    let nameFont = NSFont.systemFont(ofSize: size.height * 0.145, weight: .bold)
    let tileSide = nameFont.pointSize * 1.2
    let name = CTLineCreateWithAttributedString(NSAttributedString(
        string: "Seikai",
        attributes: [.font: nameFont, .foregroundColor: NSColor.white, .kern: -nameFont.pointSize * 0.04]
    ))
    let nameWidth = CGFloat(CTLineGetTypographicBounds(name, nil, nil, nil))
    let gap = nameFont.pointSize * 0.34
    let total = tileSide + gap + nameWidth
    let startX = (size.width - total) / 2

    let tile = CGRect(x: startX, y: (size.height - tileSide) / 2, width: tileSide, height: tileSide)
    drawMark(ctx, in: tile)

    let baseline = size.height / 2 - nameFont.capHeight / 2
    ctx.textPosition = CGPoint(x: startX + tileSide + gap, y: baseline)
    CTLineDraw(name, ctx)
}

let mac = URL(fileURLWithPath: "Sources/Platform/macOS/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = side * scale
        let data = render(width: pixels, height: pixels, opaque: false) { ctx, size in
            let inset = (size.width * 100 / 1024).rounded()
            let body = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            let radius = body.width * 0.225
            ctx.addPath(CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
            ctx.translateBy(x: inset, y: inset)
            drawBackground(ctx, body.size)
            drawMark(ctx, in: centeredMark(body.size))
        }
        try data.write(to: mac.appendingPathComponent("icon_\(side)x\(side)\(scale == 2 ? "@2x" : "").png"))
    }
}

try writeJSON(["info": info], to: root.appendingPathComponent("Contents.json"))
try writeJSON([
    "assets": [
        ["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
        ["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
        ["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"],
        ["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
    ],
    "info": info,
], to: brand.appendingPathComponent("Contents.json"))

try writeStack("App Icon", base: (400, 240), scales: [1, 2])
try writeStack("App Icon - App Store", base: (1280, 768), scales: [1])
for (name, base) in [("Top Shelf Image", (1920, 720)), ("Top Shelf Image Wide", (2320, 720))] {
    try writeImageSet(brand.appendingPathComponent("\(name).imageset", isDirectory: true),
                      name: "topshelf", base: base, scales: [1, 2], opaque: true, draw: drawTopShelf)
}
print("Wrote \(brand.path)")
