import Foundation

/// Both moving layers contain the actual artwork. Overscan must cover every
/// corner even at the largest translation, regardless of rotation.
struct TideGeometry {
    let edge: CGFloat
    let x: CGFloat
    let y: CGFloat
    let angle: CGFloat
    let echo: CGFloat
    let zoom: CGFloat

    init(size: CGSize, phase: Double, motion: LabMotion) {
        let t = phase.isFinite ? phase : 0
        edge = hypot(size.width, size.height) * 1.32
        x = edge * CGFloat(0.07 * sin(t * 0.23 + 0.8))
        y = edge * CGFloat(0.08 * sin(t * 0.177 + 0.7))
        angle = CGFloat((12 + 13 * sin(t * 0.126)) * .pi / 180)
        echo = CGFloat(0.32 + motion.level * 0.095 + motion.beat * 0.018)
        zoom = CGFloat(1.025 + motion.bass * 0.027)
    }
}

struct TideChoreography {
    static func blurMix(distance: Int, browsing: Bool) -> CGFloat {
        guard distance > 0, !browsing else { return 0 }
        return min(0.96, 0.32 + CGFloat(distance - 1) * 0.21)
    }

    static func delay(relativeIndex: Int) -> Double {
        min(0.145, 0.037 * Double(max(0, relativeIndex + 1)))
    }
}

extension LyricLine {
    /// Progress of a word in track time. Never split the length of a line into
    /// invented timings. Missing word ends inherit the next real boundary.
    func reveal(at time: Double) -> (index: Int, fraction: CGFloat)? {
        guard time.isFinite, let i = words.lastIndex(where: { $0.start <= time }) else { return nil }
        return (i, fraction(of: i, at: time))
    }

    func fraction(of index: Int, at time: Double) -> CGFloat {
        let w = words[index]
        let stop = wordEnd(index)
        guard stop > w.start else { return 0 }
        return CGFloat(min(1, max(0, (time - w.start) / (stop - w.start))))
    }
}
