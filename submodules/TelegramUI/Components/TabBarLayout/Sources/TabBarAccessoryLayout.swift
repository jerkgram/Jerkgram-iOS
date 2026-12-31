import Foundation

/// A horizontal bar can host a separate row, or lend the row to the
/// selected tab, a central accessory and search. This is independent of
/// tabBarIsCompact, which removes titles on wide layouts.
public enum TabBarAccessoryMode: Equatable {
    case hidden
    case separate
    case inline

    public static func placement(visible: Bool, hasToolbar: Bool, searching: Bool, keyboard: Bool,
                                 vertical: Bool, width: CGFloat, height: CGFloat, safeEdge: CGFloat,
                                 compactPhone: Bool, collapsed: Bool) -> Self {
        guard visible, !hasToolbar, !searching, !keyboard, !vertical,
              width - 2 * safeEdge >= 272, height >= 300 else { return .hidden }
        if collapsed && compactPhone && width <= height && width - 2 * safeEdge >= 310 { return .inline }
        return .separate
    }

    public func frame(bar: CGRect, width: CGFloat, safeEdge: CGFloat) -> CGRect {
        guard self != .hidden else { return .zero }
        let edge = max(safeEdge + 14, floor((width - 500) / 2))
        let y = self == .inline ? bar.maxY - 48 : bar.minY - 8 - 48
        return CGRect(x: edge, y: y, width: width - 2 * edge, height: 48)
    }
}

/// All frames except the three glass surfaces are relative to the central
/// capsule. Controls get a full hit target even on the narrowest phone.
public struct TabBarAccessoryRow {
    public let current: CGRect
    public let search: CGRect
    public let capsule: CGRect
    public let open: CGRect
    public let cover: CGRect
    public let text: CGRect
    public let play: CGRect
    public let next: CGRect
    public let close: CGRect

    public init(width: CGFloat, inline: Bool, height: CGFloat = 48) {
        let edge: CGFloat = inline ? 48 + (width >= 346 ? 14 : 8) : 0
        current = inline ? CGRect(x: 0, y: 0, width: 48, height: 48) : .zero
        search = inline ? CGRect(x: width - 48, y: 0, width: 48, height: 48) : .zero
        let band = max(0, width - 2 * edge)
        capsule = CGRect(x: edge, y: 0, width: band, height: height)
        // The same row can occupy a narrower header in a split view.
        // Leave the transport targets at 44 pt and drop optional items first.
        let showNext = !inline && band >= 232
        let showClose = !inline && band >= 188
        let trailing: CGFloat = showNext ? 132 : showClose ? 88 : 44
        let buttonX = max(0, band - 4 - trailing)
        open = CGRect(x: 0, y: 0, width: buttonX, height: height)
        cover = buttonX >= 96 ? CGRect(x: 8, y: (height - 32) / 2, width: 32, height: 32) : .zero
        let textX: CGFloat = cover.isEmpty ? 12 : 51
        text = CGRect(x: textX, y: (height - 34) / 2, width: max(0, buttonX - textX - 2), height: 34)
        play = CGRect(x: buttonX, y: 0, width: min(44, band), height: height)
        next = showNext ? CGRect(x: buttonX + 44, y: 0, width: 44, height: height) : .zero
        close = showClose ? CGRect(x: buttonX + trailing - 44, y: 0, width: 44, height: height) : .zero
    }
}

/// Consume the user's pan translation in window coordinates. Changing the
/// bottom inset, bouncing, restoring a folder and programmatic scrolling do
/// not constitute gestures. Require another deliberate pull to reverse.
public struct TabBarAccessoryScroll {
    private var reference: CGFloat = 0

    public init() {}

    public mutating func begin() { reference = 0 }

    public mutating func change(x: CGFloat, y: CGFloat, collapsed: Bool) -> Bool? {
        guard x.isFinite, y.isFinite, abs(y) > abs(x) * 1.25 else { return nil }
        if collapsed {
            reference = min(reference, y)
            guard y - reference >= 20 else { return nil }
        } else {
            reference = max(reference, y)
            guard reference - y >= 36 else { return nil }
        }
        reference = y
        return !collapsed
    }
}
