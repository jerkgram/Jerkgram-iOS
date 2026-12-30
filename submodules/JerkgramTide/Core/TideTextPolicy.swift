import Foundation

/// A change of load must not change the score, scroll anchor or light timing.
/// Always keep the sharp mask. Shed shadows and extra layers before motion.
enum TideTextQuality: Int, Comparable {
    case full, balanced, word, light

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    static func choose(warm: Bool, hot: Bool, critical: Bool, power: Bool, still: Bool) -> Self {
        if critical || still { return .light }
        if hot { return .word }
        if warm || power { return .balanced }
        return .full
    }

    var clusterLimit: Int {
        switch self {
        case .full: return 48
        case .balanced: return 16
        case .word, .light: return 0
        }
    }

    var glow: Bool { self == .full }
    var lift: Bool { self != .light }
}

/// Only measure CPU work inside our own display callback. A system-selected
/// refresh interval, missing callback, pause or cold frame is not CPU load.
struct TideTextPressure {
    private(set) var quality: TideTextQuality = .full
    private var slow = 0
    private var spareSeconds = 0.0

    mutating func record(cost: Double, fps: Int) {
        guard cost.isFinite, cost >= 0, cost < 0.25, (1...120).contains(fps) else { return }
        let load = cost * Double(fps)
        slow = load > 0.52 ? slow + 1 : max(0, slow - 1)
        // An occasional long callback (for example a cue crossing) should
        // cost a few samples, never lock in the lower tier for a whole song.
        let credit = load < 0.25 ? 1.0 : (load > 0.52 ? -8.0 : -2.0)
        spareSeconds = max(0, spareSeconds + credit / Double(fps))
        if slow >= 8 {
            quality = quality == .full ? .balanced : .word
        } else if spareSeconds >= 1.5 {
            quality = quality == .word ? .balanced : .full
        } else {
            return
        }
        slow = 0
        spareSeconds = 0
    }
}
