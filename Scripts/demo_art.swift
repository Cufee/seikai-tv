// SPDX-License-Identifier: MIT
// Run by demo.py in its media cache. Each landscape also yields a portrait of its sun.
import AppKit

let palettes = [
    [0x15385B, 0xF98C73, 0x394669, 0x101D40], [0x082F4E, 0x6ED6C2, 0x137479, 0x032137],
    [0x24224F, 0xF198BF, 0x745897, 0x201944], [0x8F3D51, 0xFFBF69, 0xBB5B47, 0x411E3D],
    [0x243B72, 0x97C9FE, 0x39619D, 0x0E2141], [0x1B1D36, 0xD67352, 0x6A3653, 0x181628],
    [0x193E42, 0xA5C58B, 0x39746E, 0x142539], [0x482082, 0xF4738F, 0x4C3F8F, 0x170F39],
]

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
            blue: Double(rgb & 255) / 255, alpha: 1)
}

for index in 1...Int(CommandLine.arguments[1])! {
    var seed = UInt64(index + 7)
    func random() -> Double {
        seed = seed &* 6364136223846793005 &+ 1
        return Double(seed >> 32) / 4294967296
    }
    let palette = palettes[(index - 1) % palettes.count].map(color)
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 900,
                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    let c = NSGraphicsContext.current!.cgContext
    NSGradient(colors: [palette[1], palette[1], palette[0]], atLocations: [0, 0.27, 1], colorSpace: .deviceRGB)!
        .draw(in: NSRect(x: 0, y: 0, width: 1600, height: 900), angle: 90)
    for _ in 0..<260 {
        let r = 0.5 + random() * 2.5
        c.setFillColor(NSColor.white.withAlphaComponent(random() * 0.8).cgColor)
        c.fillEllipse(in: CGRect(x: random() * 1600, y: random() * 900, width: r, height: r))
    }
    let sx = 900 + random() * 340, sy = 420 + random() * 160, radius = 100 + random() * 135
    let sunlight = color(0xFFF4C9)
    c.setFillColor(sunlight.cgColor)
    c.fillEllipse(in: CGRect(x: sx - radius, y: sy - radius, width: radius * 2, height: radius * 2))
    for _ in 0..<30 {
        c.setFillColor(palette[1].withAlphaComponent(random() * 0.7).cgColor)
        c.fillEllipse(in: CGRect(x: random() * 1600, y: random() * 370 + 200,
                                 width: 120 + random() * 520, height: random() * 16))
    }

    for layer in 0..<5 {
        let z = Double(layer), phase = random() * 7
        let ridge = palette[2].blended(withFraction: z / 4, of: palette[3])!
        c.setFillColor(ridge.withAlphaComponent(0.52 + z * 0.12).cgColor)
        c.beginPath()
        c.move(to: .zero)
        var noise = 0.0
        for x in stride(from: 0.0, through: 1600, by: 4) {
            noise = noise * 0.92 + random() * 14 - 7
            let y = 390 - 72 * z + sin(x * 0.007 + phase) * (55 + z * 6) + cos(x * 0.019 + phase) * 22 + noise
            c.addLine(to: CGPoint(x: x, y: y))
            if layer > 1 && index % 3 != 0 && random() < 0.34 {
                c.addLine(to: CGPoint(x: x + 6, y: y + random() * z * 19))
                c.addLine(to: CGPoint(x: x + 13, y: y))
            }
        }
        c.addLine(to: CGPoint(x: 1600, y: 0))
        c.fillPath()
        if layer == 3 && index % 3 == 0 {
            for x in stride(from: 0.0, to: 1600, by: 48) {
                let roof = 160 + random() * 240
                c.setFillColor(ridge.cgColor)
                c.fill(CGRect(x: x, y: 0, width: 50, height: roof))
                c.setFillColor(sunlight.withAlphaComponent(0.7).cgColor)
                for y in stride(from: roof - 14, to: 0, by: -13) where random() < 0.6 {
                    c.fill(CGRect(x: x + 6 + floor(random() * 3) * 13, y: y, width: 7, height: 5))
                }
            }
        }
    }
    c.setStrokeColor(palette[3].cgColor)
    c.setLineWidth(3)
    for _ in 0..<(3 + index % 8) {
        let x = sx - 250 + random() * 420, y = sy + random() * 200
        c.move(to: CGPoint(x: x, y: y))
        c.addQuadCurve(to: CGPoint(x: x + 14, y: y - 6), control: CGPoint(x: x + 9, y: y + 1))
        c.addQuadCurve(to: CGPoint(x: x + 28, y: y + 2), control: CGPoint(x: x + 17, y: y + 2))
        c.strokePath()
    }
    let portrait = image.cgImage!.cropping(to: CGRect(x: Int(sx) - 300, y: 0, width: 600, height: 900))!
    for (name, bitmap) in [("sky", image), ("cover", NSBitmapImageRep(cgImage: portrait))] {
        let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.91])!
        try jpeg.write(to: URL(fileURLWithPath: "\(name)\(index).jpg"), options: .atomic)
    }
}
