import Foundation

/// A reader may still be scrolling when the font finishes warming up.
/// Resolve the old row just before swapping the two complete layouts.
struct TideLyricFontAnchor {
    private let index: Int
    private let position: CGFloat

    init?(frames: [CGRect], y: CGFloat) {
        guard y.isFinite else { return nil }
        var lo = 0, hi = frames.count
        while lo < hi {
            let m = (lo + hi) / 2
            if frames[m].maxY <= y { lo = m + 1 } else { hi = m }
        }
        while lo < frames.count, frames[lo].height <= 0 { lo += 1 }
        guard lo < frames.count else { return nil }
        index = lo
        let distance = y - frames[lo].minY
        // Instrumental gaps stay the same height. Within a wrapped lyric
        // preserve the relative reading position if the number of lines changes.
        position = distance < 0 ? distance : distance / frames[lo].height
    }

    func offset(frames: [CGRect], top: CGFloat, bottom: CGFloat, viewport: CGFloat) -> CGFloat? {
        guard frames.indices.contains(index), frames[index].height > 0,
              let height = frames.last?.maxY else { return nil }
        let delta = position < 0 ? position : position * frames[index].height
        return max(-top, min(height + bottom - viewport, frames[index].minY + delta - top))
    }
}

/// Guard the dimensions that feed scroll geometry and bitmap allocation.
/// Typeface selection and file validation belong to Display.
enum TideLyricFontMetrics {
    static func usable(size: CGFloat, height: CGFloat, ascender: CGFloat, descender: CGFloat, leading: CGFloat) -> Bool {
        guard size.isFinite, size > 0, height.isFinite, ascender.isFinite,
              descender.isFinite, leading.isFinite else { return false }
        let limit = 2.0 * size
        return (0.6 * size ... limit).contains(height) && ascender > 0 && descender <= 0
            && ascender - descender <= limit && abs(leading) <= size
    }
}
