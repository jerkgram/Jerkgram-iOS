import Display
import UIKit

/// Only immutable UIFont and scalar values cross the layout and shape
/// queues. Resolve the Settings V2 choice on main once per layout, never
/// per frame or per character. Leave missing-script fallback to TextKit.
struct TideLyricFont: @unchecked Sendable {
    let value: UIFont
    private let tracking: CGFloat?

    init(system: UIFont) {
        value = system
        tracking = -min(0.65, system.pointSize * 0.015)
    }

    @MainActor
    private init(system: UIFont, weight: UIFont.Weight) {
        let candidate = Font.jerkgram(ofSize: system.pointSize, weight: weight)
        guard candidate.fontName != system.fontName,
              candidate.pointSize >= system.pointSize * 0.78,
              candidate.pointSize <= system.pointSize * 1.12 + 0.01,
              TideLyricFontMetrics.usable(size: candidate.pointSize, height: candidate.lineHeight,
                                           ascender: candidate.ascender, descender: candidate.descender,
                                           leading: candidate.leading) else {
            self.init(system: system)
            return
        }
        self.init(face: candidate)
    }

    private init(face: UIFont) {
        value = face
        // The studio tracking is tuned for the system face. A custom face
        // should retain its own kerning, connected scripts and ligatures.
        tracking = nil
    }

    @MainActor
    static func pair(size: CGFloat, traits: UITraitCollection) -> (lead: TideLyricFont, harmony: TideLyricFont) {
        let base = UIFont.systemFont(ofSize: size, weight: .bold)
        let scaled = UIFontMetrics(forTextStyle: .title1).scaledFont(for: base, maximumPointSize: 48, compatibleWith: traits)
        let backing = UIFont.systemFont(ofSize: scaled.pointSize * 0.635, weight: .semibold)
        return (Self(system: scaled, weight: .bold), Self(system: backing, weight: .semibold))
    }

    var attributes: [NSAttributedString.Key: Any] {
        var result: [NSAttributedString.Key: Any] = [.font: value]
        if let tracking { result[.kern] = tracking }
        return result
    }
}
