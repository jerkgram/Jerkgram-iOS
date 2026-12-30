import Foundation

/// All measurements are in points at the requested size. Use the actual
/// system face for the current weight and size, including optical changes.
/// Never edit a provider's font tables or change the stored text size.
struct JerkgramFontMetrics {
    let size: CGFloat
    let height: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let leading: CGFloat
    let cap: CGFloat
    let x: CGFloat

    var usable: Bool {
        guard size.isFinite, size > 0, height.isFinite, ascent.isFinite, descent.isFinite,
              leading.isFinite, cap.isFinite, x.isFinite else { return false }
        return ascent > 0 && descent >= 0 && abs(leading) <= size &&
            height >= size * 0.6 && height <= size * 2 && ascent + descent <= size * 2 &&
            cap >= 0 && x >= 0 && max(cap, x) <= size * 1.5
    }

    private var line: CGFloat { max(height, ascent + descent + max(0, leading)) }

    func fittedSize(relativeTo system: Self) -> CGFloat? {
        guard usable, system.usable, abs(size - system.size) < 0.01 else { return nil }
        // Some faces and scripts have no Latin measurements. In that case
        // fit the typographic box alone. Do not stretch glyphs independently.
        var optical: CGFloat = 1
        if cap > 0, system.cap > 0 { optical = system.cap / cap }
        if x > 0, system.x > 0 { optical = (optical + system.x / x) / 2 }
        let lineScale = system.line / line
        let baselineLimit = min((system.ascent + size * 0.055) / ascent,
                                (system.descent + size * 0.055) / max(descent, size * 0.01))
        let scale = min(1.12, lineScale, baselineLimit, max(0.90, optical))
        guard scale >= 0.78, scale * line >= system.line * 0.80 else { return nil }
        if cap > 0, system.cap > 0, cap * scale < system.cap * 0.76 { return nil }
        if x > 0, system.x > 0, x * scale < system.x * 0.74 { return nil }
        return abs(scale - 1) < 0.002 ? size : size * scale
    }

    // Optical axes may change the metrics at the resolved point size.
    func fits(_ system: Self) -> Bool {
        return usable && line <= system.line + 0.5 &&
            ascent <= system.ascent + system.size * 0.055 + 0.5 &&
            descent <= system.descent + system.size * 0.055 + 0.5
    }
}
