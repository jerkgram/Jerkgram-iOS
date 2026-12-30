import Foundation
import os

/// Opt-in local Instruments trace. Process-local counters only. No account,
/// file, provider record ID, absolute duration, playhead, query or lyrics.
enum TideProbe {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-TideProfile")
    private static let log = OSLog(subsystem: "org.jerkgram.tide", category: .pointsOfInterest)

    @MainActor private static var nextID = 0

    @MainActor static func allocate() -> Int {
        guard enabled else { return 0 }
        nextID &+= 1
        return nextID
    }

    static func lifecycle(_ name: StaticString, session: Int, screen: Int = 0) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: name, "session %d screen %d", Int32(truncatingIfNeeded: session), Int32(truncatingIfNeeded: screen))
    }

    struct Vocals: Equatable {
        let screen: Int
        let active: Int
        let right: Int
        let group: Int
        let backing: Int
        let pause: Bool
        let manual: Bool
        let expanded: Bool

        func record() {
            os_signpost(.event, log: TideProbe.log, name: "Vocals",
                        "screen %d active %d right %d group %d backing %d pause %d manual %d expanded %d",
                        Int32(truncatingIfNeeded: screen), Int32(active), Int32(right), Int32(group), Int32(backing),
                        Int32(pause ? 1 : 0), Int32(manual ? 1 : 0), Int32(expanded ? 1 : 0))
        }
    }

    struct Motion: Equatable {
        let quality: Int
        let pieces: Int
        let mobile: Int
        let depth: Bool

        func record(screen: Int) {
            os_signpost(.event, log: TideProbe.log, name: "WordMotion",
                        "screen %d quality %d pieces %d mobile %d depth %d",
                        Int32(truncatingIfNeeded: screen), Int32(quality), Int32(pieces), Int32(mobile), Int32(depth ? 1 : 0))
        }
    }

    @MainActor static func lyrics(_ desk: LyricDesk, session: Int, generation: Int) {
        guard enabled else { return }
        let saved = desk.selection?.saved
        let record = saved?.hit.record
        let provider = saved.map { $0.hit.source == .red ? 1 : 2 } ?? 0
        let input = (record?.syncedLyrics != nil ? 1 : 0) | (record?.lyricsfile != nil ? 2 : 0)
            | (saved?.ttml != nil ? 4 : 0) | (record?.plainLyrics != nil ? 8 : 0)
        var format = 0, timed = 0, rows = 0, issues = 0
        switch desk.selection?.lyrics {
        case let .timed(score)?:
            format = score.format.rawValue
            issues = score.issues.rawValue
            rows = score.lines.count
            timed = score.lines.lazy.filter { !$0.words.isEmpty }.count
        case let .plain(lines)?: rows = lines.count; format = 4
        case .instrumental?: format = 5
        case nil: break
        }
        let delta = desk.cacheDurationDelta.flatMap { value -> Int32? in
            guard value.isFinite else { return nil }
            return Int32((min(5, max(-5, value)) * 1000).rounded())
        } ?? Int32.min
        os_signpost(.event, log: log, name: "Lyrics",
                    "session %d generation %d cache %d source %d inputs %d format %d rows %d word_rows %d issues %d manual %d corrected %d delta_ms %d",
                    Int32(truncatingIfNeeded: session), Int32(truncatingIfNeeded: generation), Int32(desk.cacheEvent.rawValue),
                    Int32(provider), Int32(input), Int32(format), Int32(rows), Int32(timed), Int32(issues),
                    Int32(saved?.manual == true ? 1 : 0), Int32(saved?.corrected == true ? 1 : 0), delta)
    }

    static func event(_ name: StaticString) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: name)
    }

    static func begin(_ name: StaticString) -> OSSignpostID? {
        guard enabled, log.signpostsEnabled else { return nil }
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return id
    }

    static func end(_ name: StaticString, _ id: OSSignpostID?) {
        guard let id else { return }
        os_signpost(.end, log: log, name: name, signpostID: id)
    }

    struct Mode: Equatable {
        let screen: Int
        let thermal: Int
        let lowPower: Bool
        let reduce: Bool
        let opaque: Bool
        let wantsMetal: Bool
        let ready: Bool
        let failed: Bool
        let field: Int
        let visible: Bool
        let failure: Int
        let retries: Int
        let tier: Int
        let quality: Int
        let voice: Bool
        let reading: Bool

        func record() {
            os_signpost(.event, log: TideProbe.log, name: "Mode",
                        "thermal %d power %d reduced %d opaque %d dynamic %d ready %d failed %d field_hz %d screen %d",
                        Int32(thermal), Int32(lowPower ? 1 : 0), Int32(reduce ? 1 : 0), Int32(opaque ? 1 : 0),
                        Int32(wantsMetal ? 1 : 0), Int32(ready ? 1 : 0), Int32(failed ? 1 : 0), Int32(field), Int32(truncatingIfNeeded: screen))
            os_signpost(.event, log: TideProbe.log, name: "Renderer",
                        "screen %d visible %d failure %d retries %d tier %d quality %d voice %d reading %d",
                        Int32(truncatingIfNeeded: screen), Int32(visible ? 1 : 0), Int32(failure),
                        Int32(clamping: retries), Int32(tier), Int32(quality), Int32(voice ? 1 : 0), Int32(reading ? 1 : 0))
        }
    }

    static func response(at time: Double, began: Double, target: Double, screen: Int) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: "TransportResponse", "callback_ms %.3f predicted_ms %.3f screen %d",
                    max(0, time - began) * 1000, max(0, target - began) * 1000, Int32(truncatingIfNeeded: screen))
    }

    static func volume(publicAxis: CGFloat, measuredAxis: CGFloat, found: Bool) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: "VolumeAxis", "native %.3f rail %.3f sampled %d",
                    Double(publicAxis), Double(measuredAxis), Int32(found ? 1 : 0))
    }

    static func gpu(_ seconds: Double, pixels: CGSize, success: Bool, screen: Int) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: "GPU", "ms %.3f width %d height %d ok %d screen %d",
                    seconds * 1000, Int32(pixels.width), Int32(pixels.height), Int32(success ? 1 : 0), Int32(truncatingIfNeeded: screen))
    }

    static func render(_ elapsed: Double, screen: Int) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: "RenderTime", "render_ms %.3f screen %d",
                    elapsed * 1000, Int32(truncatingIfNeeded: screen))
    }

    static func tick(_ delta: Double, target: Int, screen: Int) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: "Display", "gap_ms %.3f requested_hz %d screen %d",
                    delta * 1000, Int32(target), Int32(truncatingIfNeeded: screen))
    }
}
