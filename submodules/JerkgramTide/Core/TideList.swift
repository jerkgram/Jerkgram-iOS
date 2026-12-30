import Foundation

/// A queue is scrubbed with the rest of the player. Derive every stagger
/// from the same progress so reversing an unfinished drag retraces it.
enum TideList {
    struct Pose: Equatable {
        let x: Double
        let y: Double
        let scale: Double
        let opacity: Double
    }

    /// The heading precedes the first visible record. Limit the delay on
    /// tall screens so newly visible records are never stuck under the fold.
    static func pose(_ progress: Double, row: Int) -> Pose {
        let depth = Double(min(8, max(-1, row)) + 1)
        let start = 0.045 * depth
        let end = 0.69 + 0.31 * depth / 9
        let t = min(1, max(0, (progress - start) / (end - start)))
        let tail = 1 - t
        // Ease into motion at the start, then spend the last part of the
        // travel settling at the baseline. Alpha resolves slightly earlier.
        let remaining = min(1, tail * tail * tail * (1 + 3 * t))
        let fade = min(1, t * 1.48)
        return Pose(x: (15 + depth * 4.5) * remaining,
                    y: (12 + depth * 5.5) * remaining,
                    scale: 1 - (0.025 + depth * 0.004) * remaining,
                    opacity: fade * fade * (3 - 2 * fade))
    }
}
