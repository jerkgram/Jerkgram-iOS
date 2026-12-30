import Foundation

/// Score.voices already returns the next change, including the earliest
/// ending of overlapping singers. Retain the array only for this interval.
/// The pane replaces this cursor whenever its projected score changes.
struct TideVoiceCursor {
    typealias Value = (index: Int?, active: [Int], next: Double?)
    private var start = Double.infinity
    private var last: Value?
    private(set) var lookups = 0

    mutating func voices(at time: Double, score: Score) -> Value {
        if let last, time >= start, time < (last.next ?? .infinity) { return last }
        guard time.isFinite else { return (nil, [], nil) }
        let result = score.voices(at: time)
        lookups &+= 1
        start = time
        last = result
        return result
    }
}

/// Manual reading uses the existing display clock. Pause, buffering,
/// backgrounding or a finger on the text start a fresh grace period.
struct TideReadingReturn {
    private var deadline: Double?

    mutating func reset() { deadline = nil }

    mutating func due(host: Double, playing: Bool, interacting: Bool) -> Bool {
        guard playing, !interacting, host.isFinite else { reset(); return false }
        guard let deadline else {
            self.deadline = host + 4.5
            return false
        }
        guard host >= deadline else { return false }
        reset()
        return true
    }
}

enum TideLyricCadence {
    /// Restore the high cadence before the 200 ms focus transition.
    /// Even a stationary field can take 1/15 s to deliver its next tick.
    static func moving(playing: Bool, time: Double, rate: Double, nextVoice: Double?,
                       nextWord: Double?, interlude: Bool) -> Bool {
        guard playing, time.isFinite else { return false }
        let advance = max(0.1, rate.isFinite && rate > 0 ? rate : 1) * 0.085
        return interlude || (nextWord ?? .infinity) <= time + advance ||
            (nextVoice ?? .infinity) <= time + 0.20 + advance
    }
}
