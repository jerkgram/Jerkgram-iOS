import Foundation
import SettingsUI

enum TrioSelection: Equatable {
    case winter(WinterSettings.Decoration)
    case exclusive(ExclusiveArt)

    var art: TrioArt {
        switch self {
        case let .winter(value): return .art(value)
        case let .exclusive(value): return value.art
        }
    }
    var personal: Bool { if case .exclusive = self { return true }; return false }
}

// Eligibility and overrides belong to WinterSettings. Only the pair is
// nondeterministic, with exactly one draw per opening, shared across updates.
struct TrioVisit {
    private let pair: ExclusiveArt

    init(draw: () -> Bool = { Bool.random() }) {
        pair = draw() ? .cross : .wired
    }

    func resolve(enabled: Bool, choice: @autoclosure () -> WinterSettings.Decoration?) -> TrioSelection? {
        guard enabled, let value = choice() else { return nil }
        if value == .pair { return .exclusive(pair) }
        if let personal = ExclusiveArt(rawValue: value.rawValue) { return .exclusive(personal) }
        return .winter(value)
    }
}

// Only the two endpoints agree. A reversal retraces the current clip.
struct TrioPhotoCursor {
    struct Sample: Equatable {
        let restore: Bool
        let index: Int
    }
    private(set) var fromPhoto = false

    mutating func observe(_ progress: CGFloat) {
        if progress <= 0 { fromPhoto = false }
        if progress >= 1 { fromPhoto = true }
    }

    mutating func sample(_ progress: CGFloat, art: TrioArt) -> Sample {
        let p = min(1, max(0, progress))
        observe(p)
        let count = fromPhoto ? art.restore.frames : art.hide.frames
        let position = fromPhoto ? 1 - p : p
        return Sample(restore: fromPhoto, index: Int((position * CGFloat(count - 1)).rounded()))
    }
}

// One instance per profile opening. Only a confirmed clean frame starts the hidden interval.
struct TrioPlayback {
    static func allowsMotion(reduceMotion: Bool, serious: Bool) -> Bool {
        !reduceMotion && !serious
    }
    static func interval(telegramSaving: Bool, lowPower: Bool) -> Double {
        lowPower || telegramSaving ? 30 : 15
    }
    enum Phase: Equatable {
        case idle, entry, ambient, tap, hide, clearing, hidden, restore
    }
    private(set) var phase: Phase = .idle
    private(set) var deadline: Double?
    private(set) var consumed = false
    mutating func photoTookOver() { consumed = true }
    private var lastAmbient: Int?
    private var lastTap: Int?
    private(set) var failed = Set<Phase>()

    private var ordered = false
    private var proposed: Int?
    private(set) var cycles = 0

    mutating func interruptIdle() { cycles = 0 }

    mutating func finishedCycle(saving: Bool) -> Bool {
        guard phase == .idle, canAmbient else { return false }
        cycles += 1
        guard cycles >= (saving ? 10 : 5) else { return false }
        cycles = 0
        return start(.ambient)
    }

    // One retry per clip. Ordered requests advance only once the player starts.
    private var ambientFailures = [0, 0, 0]
    private var tapFailures = [0, 0, 0]

    var canAmbient: Bool { ambientFailures.contains { $0 < 2 } }

    mutating func selectionChanged(art: TrioArt? = nil, ordered: Bool = false) {
        stop()
        failed.removeAll()
        lastAmbient = nil
        lastTap = nil
        self.ordered = ordered
        proposed = nil
        ambientFailures = Array(repeating: 0, count: art?.ambient.count ?? ambientFailures.count)
        tapFailures = Array(repeating: 0, count: art?.tap.count ?? tapFailures.count)
    }

    mutating func variant(tap: Bool, random: (Range<Int>) -> Int = { Int.random(in: $0) }) -> Int {
        let last = tap ? lastTap : lastAmbient
        let counts = tap ? tapFailures : ambientFailures
        // start() admits a category only while at least one clip is available.
        var candidates = counts.indices.map { ((last ?? -1) + 1 + $0) % counts.count }.filter { counts[$0] < 2 }
        if candidates.count > 1 { candidates.removeAll { $0 == last } }
        if ordered {
            proposed = candidates[0]
            return candidates[0]
        }
        let index = candidates[random(candidates.indices)]
        if tap { lastTap = index } else { lastAmbient = index }
        return index
    }

    mutating func didStart() {
        guard let index = proposed else { return }
        if phase == .tap { lastTap = index }
        if phase == .ambient { lastAmbient = index }
        proposed = nil
    }

    var acceptsTouch: Bool {
        switch phase {
        case .entry, .idle, .tap, .ambient: return true
        default: return false
        }
    }

    mutating func start(_ next: Phase) -> Bool {
        switch next {
        case .entry:
            guard !consumed, phase == .idle else { return false }
            consumed = true
        case .ambient:
            guard canAmbient, phase == .idle else { return false }
        case .tap:
            guard tapFailures.contains(where: { $0 < 2 }), acceptsTouch, phase != .tap else { return false }
        case .hide:
            guard acceptsTouch else { return false }
        default: return false
        }
        guard !failed.contains(next) || next == .hide else { return false }
        proposed = nil
        interruptIdle()
        phase = next
        return true
    }

    mutating func stop(failure: Bool = false, invalid: Bool = false) {
        if phase != .idle { consumed = true }
        if failure {
            switch phase {
            case .ambient:
                if let i = proposed ?? lastAmbient { ambientFailures[i] = invalid ? 2 : ambientFailures[i] + 1 }
            case .tap:
                if let i = proposed ?? lastTap { tapFailures[i] = invalid ? 2 : tapFailures[i] + 1 }
            default: failed.insert(phase)
            }
        }
        proposed = nil
        interruptIdle()
        switch phase {
        case .hidden, .clearing: break
        case .hide: phase = .clearing
        default: phase = .idle
        }
    }

    mutating func confirmed(at now: Double) {
        guard phase == .clearing else { return }
        deadline = now + 5
        phase = .hidden
    }

    mutating func expire(at now: Double, animated: Bool) {
        guard phase == .hidden, let deadline, now >= deadline else { return }
        self.deadline = nil
        phase = animated && !failed.contains(.restore) ? .restore : .idle
    }

    static func safeOpacity(clearance: Double) -> Double {
        return opacity(progress: 1 - clearance / 3)
    }

    static func opacity(progress: Double) -> Double {
        let t = min(1, max(0, progress))
        return 1 - t * t * (3 - 2 * t)
    }
}
