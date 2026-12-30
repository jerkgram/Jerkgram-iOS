import Foundation

/// Media-time animation, also used by the diagnostic renderer. No stateful
/// per-letter clocks: a seek, a pause and a change of rate all land on the
/// same pose for the same word fraction. Distances are in display points.
enum TideInk {
    struct Pose {
        let lift: Double
        let scale: Double
        let glow: Double
        let opacity: Double

        var stationary: Pose { Pose(lift: 0, scale: 1, glow: glow, opacity: opacity) }

        static let rest = Pose(lift: 0, scale: 1, glow: 0, opacity: 1)
    }

    struct Row {
        let lift: Double
        let scale: Double
        let blur: Double
        let opacity: Double
    }

    private static func unit(_ t: Double) -> Double { min(1, max(0, t)) }

    private static func ease(_ t: Double) -> Double {
        let x = unit(t)
        return x * x * (3 - 2 * x)
    }

    /// The entire word rises on a single breath. A moving highlight gives
    /// adjacent clusters slightly different elevations at the same instant.
    /// Both endpoint velocities are zero. The front itself remains linear
    /// in the source interval, including during the release of a long note.
    static func glyph(progress: Double, duration: Double, center: Double, backing: Bool = false) -> Pose {
        guard progress > 0, progress < 1, duration.isFinite, duration > 0, center.isFinite else { return .rest }
        let length = ease((duration - 0.16) / 0.54)
        let sustain = ease((duration - 0.58) / 0.82)
        let attack = ease(progress / min(0.37, 0.24 / duration))
        let release = ease((1 - progress) / min(0.49, 0.36 / duration))
        // Long, separately timed syllables keep a low halo beyond the
        // narrow crest. Its release follows the actual end of this span.
        let envelope = attack * release * (backing ? 0.66 : 1)
        let weight = envelope * length
        // Short syllables still need a visible highlight. Do not lift
        // them more quickly or let their light trail into the next cue.
        let light = envelope * max(length, 0.60 * ease((duration - 0.045) / 0.08))
        let distance = (progress - unit(center) - 0.035) / (0.32 - 0.14 * sustain)
        let crest = exp(-0.5 * distance * distance)
        let breath = 0.5 + 0.5 * sin(progress * .pi)
        return Pose(lift: weight * (0.76 + 0.94 * sustain * breath + (0.94 + 2.56 * sustain) * crest),
                    scale: 1 + weight * (0.012 + 0.038 * sustain) * crest,
                    glow: light * (0.11 + 0.19 * sustain * breath + (0.31 + 0.36 * sustain) * crest),
                    opacity: 1)
    }

    /// Optical progress is strictly linear in the supplied interval. The
    /// position of a letter has its own response. On a held note its crest
    /// follows the leading edge, then settles on the sung baseline. Reuse
    /// these coefficients across the visible fragments of one timed span.
    struct Articulation {
        let progress: Double
        let duration: Double
        let backing: Bool
        let hold: Double
        private let support: Double
        private let sustain: Double
        private let release: Double
        private let reach: Double

        static func baseline(backing: Bool) -> Double { backing ? 1.32 : 2 }

        init(progress: Double, duration: Double, backing: Bool, raised: Bool) {
            self.duration = duration.isFinite && duration > 0 ? duration : 0
            self.progress = progress.isFinite && self.duration > 0 ? unit(progress) : 0
            self.backing = backing
            hold = raised ? Self.baseline(backing: backing) : 0
            support = backing ? 0.66 : 1
            sustain = ease((self.duration - 0.46) / 1.74)
            release = ease((1 - self.progress) * self.duration / 0.065)
            reach = min(0.54, 1.56 / max(0.1, self.duration))
        }

        func pose(center: Double, moving: Bool) -> Pose {
            guard progress > 0, center.isFinite else { return .rest }
            if progress == 1 { return Pose(lift: moving ? hold : 0, scale: 1, glow: 0, opacity: 1) }
            let pulse = sustain < 1 || !moving
                ? TideInk.glyph(progress: progress, duration: duration, center: center, backing: backing) : Pose.rest
            guard moving else { return pulse.stationary }
            let rise = hold * ease(progress / 0.80)
            let quick = Pose(lift: rise + 0.47 * pulse.lift, scale: pulse.scale, glow: pulse.glow, opacity: 1)
            guard sustain > 0 else { return quick }
            // Stagger the peaks in reading order. Limit the lag in real
            // media seconds on very long spans (a whole word or phrase).
            let x = unit(center)
            let crest = min(0.985, 0.61 + 0.43 * x, x + 1.65 / duration)
            let attack = ease(1 + (progress - crest) / reach)
            let decay = max(0, progress - crest) * duration
            let wave = attack * release / (1 + 3.1 * decay * decay)
            let bright = wave * wave * wave
            // A mixed row can contain a joined script that must stay on
            // its original baseline. Keep the crest of safe fragments.
            let note = hold * (1 - (1 - attack) * release) + (support * 4.34 - hold) * wave
            let halo = support * (0.18 * wave + 0.80 * bright * bright)
            return Pose(lift: quick.lift + (note - quick.lift) * sustain,
                        scale: quick.scale + (1 + 0.112 * support * wave - quick.scale) * sustain,
                        glow: quick.glow + (halo - quick.glow) * sustain, opacity: 1)
        }
    }

    static func row(emphasis: Double, blur: Double, backing: Bool = false) -> Row {
        let light = unit(emphasis)
        let depth = unit(blur)
        let soft = depth * (0.52 + 0.48 * depth)
        let attenuation = 1 - pow(1 - soft, 2.5)
        let body = (backing ? 0.44 : 0.51) - 0.315 * attenuation
        return Row(lift: (backing ? 1.2 : 1.9) * light,
                   scale: 1 - 0.014 * (1 - light) - 0.018 * soft,
                   blur: soft, opacity: body + ((backing ? 0.48 : 0.54) - body) * light)
    }

    /// The travelling light indicates progress through a known interlude.
    /// A dot rises once and stays filled. It never simulates a beat.
    static func dot(index: Int, progress: Double, duration: Double) -> Pose {
        guard progress > 0, progress < 1, duration.isFinite, duration > 0 else {
            return Pose(lift: 0, scale: 0.72, glow: 0, opacity: 0)
        }
        let presence = ease(progress * duration / 0.24) * ease((1 - progress) * duration / 0.29)
        let step = progress * 3 - Double(index)
        let wave = ease((step + 0.24) / 0.74) * ease((1.24 - step) / 0.74)
        return Pose(lift: 4.8 * wave, scale: 0.76 + 0.54 * wave + 0.16 * ease(step),
                    glow: 0.82 * wave, opacity: presence * (0.30 + 0.70 * ease(step + 0.24)))
    }

    /// An interactive projection of the existing transition. No scheduled
    /// delays survive reversal or cancellation of the user's gesture.
    static func entrance(progress: Double, relative: Int) -> (offset: Double, opacity: Double) {
        let distance = min(5, abs(Double(relative)))
        let lead = 0.055 * distance
        let p = unit((progress - lead) / (1 - lead))
        let offset = (relative < 0 ? -1.0 : 1.0) * (16 + distance * 10)
        return (offset * (1 - ease(p)), ease(p / 0.74))
    }
}

extension TideInk {
    /// One moving edge in visual advance space, even for wrapped words.
    /// The ramp widens on a sustained vowel and never extends past the
    /// start or end of its authored interval.
    struct Front {
        let edge: CGFloat
        let radius: CGFloat
        init(fraction: CGFloat, width: CGFloat, duration: Double) {
            let sustain = CGFloat(TideInk.ease((duration - 0.26) / 0.94))
            radius = min(width * 0.36, 7 + sustain * 9)
            edge = (width + 2 * radius) * min(1, max(0, fraction)) - radius
        }

        static func intensity(_ x: CGFloat) -> CGFloat {
            let t = min(1, max(0, x))
            return t * t * (3 - 2 * t)
        }
    }
}
