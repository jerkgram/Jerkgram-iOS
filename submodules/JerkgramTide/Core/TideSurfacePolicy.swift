import Foundation

// Only these ordinals enter the local instruments stream.
enum TideFieldFailure: Int {
    case none, pipeline, drawable, commandBuffer, encoder, completion, timeout
}

/// One active submission per surface. A missing completion cannot be
/// distinguished from a slow GPU by inspecting render cost. Only look at
/// this deadline when another moving frame arrives on the existing clock.
struct TideFieldFlight {
    private var submittedAt: Double?
    var pending: Bool { submittedAt != nil }

    mutating func begin(at time: Double) { submittedAt = time }
    mutating func end() { submittedAt = nil }

    func expired(at time: Double) -> Bool {
        guard let submittedAt else { return false }
        // Exceeds a drawable timeout and normal handoff jitter. Each
        // bounded drawable retry starts a fresh deadline.
        return time - submittedAt >= 3
    }
}

/// One recovery sequence belongs to one backdrop. Preparing a pipeline is
/// not evidence of recovery. The GPU must deliver a frame. A surface that
/// repeatedly fails on its second frame has the same retry limit.
struct TideFieldRecovery {
    private(set) var failure = TideFieldFailure.none
    private(set) var retries = 0
    private var readySince: Double?
    private var nextProbe: Double?
    private var earliestResumeProbe = 0.0

    // After three short attempts the original display clock may probe a
    // failed dynamic surface. No new timer and no work on a paused track.
    mutating func resumeIfDue(at time: Double, resumed: Bool = false) -> Bool {
        // Do not wait up to two minutes after returning to playback. A
        // pause/play loop still cannot bypass the last short retry interval.
        if resumed, let nextProbe { self.nextProbe = min(nextProbe, earliestResumeProbe) }
        guard failure != .none, let nextProbe, time >= nextProbe else { return false }
        retry()
        return true
    }

    mutating func failed(_ cause: TideFieldFailure, at time: Double) -> Double? {
        if let readySince, time - readySince >= 10 { retries = 0 }
        readySince = nil
        failure = cause
        nextProbe = nil
        switch retries {
        case 0: return 0.75
        case 1: return 2
        case 2: return 6
        default:
            // Slow probes at 30, 60 and then every 120 active wall seconds.
            // One success followed by an immediate error does not reset
            // this backoff. A stable surface earns a new short burst.
            nextProbe = time + (retries == 3 ? 30 : (retries == 4 ? 60 : 120))
            earliestResumeProbe = time + 6
            return nil
        }
    }

    mutating func retry() {
        failure = .none
        nextProbe = nil
        retries += 1
    }

    mutating func delivered(at time: Double) {
        readySince = time
        nextProbe = nil
        failure = .none
    }
}

/// Queue a pose and share the immutable palette. Expand it into Metal
/// uniforms only when a drawable and command encoder are both available.
struct TideFieldPose: Equatable {
    let phase: Double
    let motion: LabMotion
    let light: Bool
    let reading: Double
    let palette: TidePalette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.phase == rhs.phase && lhs.reading == rhs.reading && lhs.light == rhs.light
            && lhs.motion.bass == rhs.motion.bass && lhs.motion.level == rhs.motion.level
            && lhs.motion.beat == rhs.motion.beat && lhs.palette == rhs.palette
    }

    var metalPacket: [TidePalette.Color] {
        palette.uniforms(phase: phase, motion: motion, light: light, detail: true, reading: reading, lights: true)
    }

    var uniforms: [TidePalette.Color] {
        // Even the lowest tier keeps both pigment samples and the glints.
        palette.uniforms(phase: phase, motion: motion, light: light, detail: true, reading: reading)
    }
}
