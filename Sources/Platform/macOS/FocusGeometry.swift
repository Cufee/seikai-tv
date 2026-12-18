import CoreGraphics

/// The geometry of a tvOS-style directional move, free of SwiftUI so it can be tested on its own.
/// Frames are in window coordinates with y growing downward.
enum FocusDirection: Sendable {
    case up, down, left, right
}

enum FocusGeometry {
    /// How far `target` is from `origin` in `direction`, or nil when it is not that way at all: it
    /// must start past the origin's centre and reach past its far edge, and a sideways target must
    /// share some height with the origin. Distance along the arrow
    /// counts once. A target outside the origin's row (or column) pays for the gap across the arrow
    /// and a fixed step on top, so the next poster in a row wins over a nearer one in the row above.
    static func score(from origin: CGRect, to target: CGRect, _ direction: FocusDirection) -> CGFloat? {
        let along: CGFloat
        let gapAcross: CGFloat
        let centreAcross: CGFloat
        switch direction {
        case .right:
            guard target.minX >= origin.midX, target.maxX > origin.maxX + 1 else { return nil }
            along = max(0, target.minX - origin.maxX)
        case .left:
            guard target.maxX <= origin.midX, target.minX < origin.minX - 1 else { return nil }
            along = max(0, origin.minX - target.maxX)
        case .down:
            guard target.minY >= origin.midY, target.maxY > origin.maxY + 1 else { return nil }
            along = max(0, target.minY - origin.maxY)
        case .up:
            guard target.maxY <= origin.midY, target.minY < origin.minY - 1 else { return nil }
            along = max(0, origin.minY - target.maxY)
        }
        switch direction {
        case .left, .right:
            gapAcross = max(0, max(target.minY - origin.maxY, origin.minY - target.maxY))
            centreAcross = abs(target.midY - origin.midY)
            // Sideways stays level, as on tvOS: Right at the end of a row does nothing rather than
            // climbing to the tab bar above it.
            if gapAcross > 0 { return nil }
        case .up, .down:
            gapAcross = max(0, max(target.minX - origin.maxX, origin.minX - target.maxX))
            centreAcross = abs(target.midX - origin.midX)
        }
        return along + gapAcross * 3 + (gapAcross > 0 ? 300 : 0) + centreAcross * 0.05
    }

    /// The index of the best target in `direction`, if any is that way.
    static func best(from origin: CGRect, _ direction: FocusDirection, among targets: [CGRect]) -> Int? {
        var best: (Int, CGFloat)?
        for (index, frame) in targets.enumerated() {
            guard let s = score(from: origin, to: frame, direction) else { continue }
            if best == nil || s < best!.1 { best = (index, s) }
        }
        return best?.0
    }

    /// Entering a section (a shelf, a grid row): the item closest to where focus came from, measured
    /// across the arrow, so Down from the third poster of one row lands under it in the next.
    static func entry(from origin: CGRect, _ direction: FocusDirection, among targets: [CGRect]) -> Int? {
        targets.indices.min { a, b in
            entryDistance(origin, targets[a], direction) < entryDistance(origin, targets[b], direction)
        }
    }

    private static func entryDistance(_ origin: CGRect, _ target: CGRect, _ direction: FocusDirection) -> CGFloat {
        switch direction {
        case .up, .down: abs(target.midX - origin.midX) + abs(target.midY - origin.midY) * 0.3
        case .left, .right: abs(target.midY - origin.midY) + abs(target.midX - origin.midX) * 0.3
        }
    }
}
