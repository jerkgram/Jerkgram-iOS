import Foundation

enum TideTransportGeometry {
    static func pixel(fraction: Double, width: CGFloat, scale: CGFloat) -> Int {
        guard width.isFinite, fraction.isFinite, scale.isFinite else { return 0 }
        return Int((min(1, max(0, fraction)) * min(32768, max(0, Double(width))) * min(8, max(1, Double(scale)))).rounded())
    }

    /// Reject a thumb, route glyph, solid background or two conflicting rails.
    /// Pixel centers are in the same coordinate system as CALayer bounds.
    static func rail(_ rows: [Int], width: Int, scale: CGFloat) -> CGFloat? {
        guard width >= 32, scale > 0, scale.isFinite, let first = rows.firstIndex(where: { $0 * 2 > width }),
              let last = rows.lastIndex(where: { $0 * 2 > width }),
              CGFloat(last - first + 1) <= 10 * scale,
              rows[first...last].allSatisfy({ $0 * 2 > width }) else { return nil }
        return CGFloat(first + last + 1) / (2 * scale)
    }

    static func ink(_ rows: [Int], scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0, let first = rows.firstIndex(where: { $0 > 0 }),
              let last = rows.lastIndex(where: { $0 > 0 }) else { return 0 }
        return CGFloat(first + last + 1 - rows.count) / (2 * scale)
    }
}
