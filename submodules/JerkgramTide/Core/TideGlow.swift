import Foundation

/// TextKit owns the column; Core Animation composites a wider halo after
/// the glyph's progress mask and transform. Nothing is added to row rasters.
struct TideGlow: Equatable {
    static let shadowRadius: CGFloat = 7
    static let rasterInset: CGFloat = 10
    let side: CGFloat

    init() { side = 0 }

    init(stage: TideStage, safe: CGRect) {
        let page = stage.page
        let right = (stage.wide ? stage.data.minX : safe.maxX) - page.maxX
        // 18 pt is also the gap between the lyrics and queue pages.
        // Preserve the full separation even in a cancelled page turn.
        side = max(0, min(18, page.minX - safe.minX, right))
    }

    func expanded(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: -side, dy: 0)
    }

    func column(_ bounds: CGRect) -> CGRect {
        bounds.insetBy(dx: min(side, bounds.width / 2), dy: 0)
    }

    static func canvas(width: CGFloat, height: CGFloat) -> CGSize {
        CGSize(width: width + 2 * rasterInset, height: height + 2 * rasterInset)
    }

    static func fade(in bounds: CGRect, occluded: CGFloat) -> (frame: CGRect, top: CGFloat, bottom: CGFloat) {
        let h = max(1, bounds.height - occluded)
        return (CGRect(x: 0, y: 0, width: bounds.width, height: h),
                min(0.10, 36 / h), 1 - min(0.22, 94 / h))
    }
}
