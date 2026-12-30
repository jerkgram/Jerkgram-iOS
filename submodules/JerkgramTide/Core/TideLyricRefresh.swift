import Foundation

// An automatic replacement has a much higher bar than a first selection.
// In particular, changing the provider, duration error or tokenization is
// never a reason to replace a working score.
extension LyricSelection {
    var mayImprove: Bool {
        guard !saved.corrected else { return false }
        if case .instrumental = lyrics { return false }
        return true
    }

    private struct Detail {
        var leads = Set<String>()
        var voices = Set<String>()
        var intervals = 0
        var groups = 0
        var backing = 0
        var timedBacking = 0
        var words = 0.0
        var subdivided = 0

        init(_ score: Score) {
            words = score.wordCoverage
            intervals = score.lines.reduce(0) { $0 + $1.words.count }
            for line in score.lines {
                if let first = line.words.first, line.words.contains(where: { $0.start > first.start }) {
                    subdivided += 1
                }
            }
            for part in score.parts {
                if part.lane != .ensemble, let id = part.singer { voices.insert(id) }
                if part.isBacking {
                    backing += 1
                    if part.line.hasTimedWords { timedBacking += 1 }
                    continue
                }
                if part.lane == .ensemble { groups += 1 }
                else if let singer = part.singer { leads.insert(singer) }
            }
        }

        func richer(than old: Detail, equalRED: Bool) -> Bool {
            let solos = max(1, leads.count), previous = max(1, old.leads.count)
            // Small token-count changes follow different syllable splits.
            // A whole paragraph timed as one token is not word sync.
            guard intervals * 4 >= old.intervals * 3, max(1, voices.count) >= max(1, old.voices.count),
                  words >= old.words, solos >= previous, groups >= old.groups,
                  backing >= old.backing, timedBacking >= old.timedBacking else { return false }
            guard subdivided * 4 >= old.subdivided * 3 else { return false }
            if equalRED, intervals >= old.intervals, subdivided >= old.subdivided { return true }
            return (words > old.words && subdivided > 0) || (old.subdivided == 0 && subdivided > 0)
                || solos > previous || groups > old.groups || voices.count > max(1, old.voices.count)
                || backing > old.backing || timedBacking > old.timedBacking
        }
    }

    func improves(_ previous: LyricSelection, query: TrackQuery) -> Bool {
        guard previous.mayImprove, !saved.corrected, previous.saved.hit.matches(query),
              saved.hit.matches(query), TrackQuery.compatible(saved.hit.duration, previous.saved.hit.duration),
              case let .timed(next) = lyrics, !next.incomplete,
              next.issues.intersection([.clipped, .damagedRow, .rejectedDocument]).isEmpty else { return false }
        if previous.saved.hit.source == .red {
            guard saved.hit.source == .red, let prior = previous.saved.hit.isrc, saved.hit.isrc == prior else { return false }
        }
        let oldLines: [String]
        switch previous.lyrics {
        case .instrumental: return false
        case let .plain(lines): oldLines = lines
        case let .timed(old):
            // Prefer RED at a genuine tie only. Preserve every phrase
            // and its word clocks even when document totals look identical.
            let equalRED = saved.hit.source == .red && previous.saved.hit.source == .lib &&
                old.lines.count == next.lines.count && zip(old.lines, next.lines).allSatisfy { a, b in
                    LyricHit.key(a.text) == LyricHit.key(b.text) && abs(a.start - b.start) <= 0.5 &&
                    a.words.count == b.words.count && zip(a.words, b.words).allSatisfy { abs($0.start - $1.start) <= 0.5 }
                }
            guard Detail(next.forDisplay(duration: query.duration)).richer(than: Detail(old.forDisplay(duration: query.duration)), equalRED: equalRED),
                  Self.covers(old, with: next) else { return false }
            oldLines = old.lines.map(\.text)
        }
        return Self.similar(oldLines, next.lines.map(\.text))
    }

    private static func covers(_ old: Score, with next: Score) -> Bool {
        // LRC often supplies only a start; its inferred end can be the
        // duration of the entire song. Compare actual cues, including the
        // last word when a provider wraps a long outro into a single row.
        guard let a = old.lines.first(where: { !$0.text.isEmpty }),
              let b = next.lines.first(where: { !$0.text.isEmpty }),
              TrackQuery.compatible(a.start, b.start) else { return false }
        if let last = old.lines.compactMap({ $0.words.last?.start }).max() {
            guard let end = next.lines.compactMap({ $0.words.last?.start }).max(), end >= last - 3 else { return false }
            if old.wordCoverage == 1 && !TrackQuery.compatible(last, end) { return false }
        }
        if old.wordCoverage < 1, let last = old.lines.last(where: { !$0.text.isEmpty }) {
            guard let end = next.lines.last(where: { !$0.text.isEmpty }), end.start >= last.start - 3 else { return false }
        }
        if let prior = old.lines.last(where: { !$0.text.isEmpty }),
           let latest = next.lines.last(where: { !$0.text.isEmpty }) {
            let from = LyricHit.key(prior.text), to = LyricHit.key(latest.text)
            // Minor spelling differences at the end of a word are common.
            // Reject a distinctly truncated final phrase even if its loss
            // would be invisible in the document-wide length ratio.
            if !to.isEmpty, to.count * 10 < from.count * 9, from.hasPrefix(to) { return false }
        }
        // Whole-document totals can hide a lost word clock, a displaced
        // verse or a label moved to a different phrase. Align unambiguous
        // anchors, leaving repeated choruses and changed wraps to the
        // document checks. Compare independent onsets, not just span count.
        let source = Dictionary(grouping: old.lines.indices, by: { LyricHit.key(old.lines[$0].text) })
        let target = Dictionary(grouping: next.lines.indices, by: { LyricHit.key(next.lines[$0].text) })
        var latestMain = -1
        for i in old.lines.indices {
            let from = old.lines[i]
            let key = LyricHit.key(from.text)
            guard !key.isEmpty, source[key]?.count == 1, let matches = target[key],
                  matches.count == 1, let j = matches.first else { continue }
            let to = next.lines[j]
            guard TrackQuery.compatible(from.words.first?.start ?? from.start, to.words.first?.start ?? to.start),
                  !from.hasTimedWords || to.hasTimedWords,
                  old.part(i)?.isBacking != true || next.part(j)?.isBacking == true,
                  old.lane(i) != .ensemble || next.lane(j) == .ensemble else { return false }
            if Set(from.words.map(\.start)).count > 1 && Set(to.words.map(\.start)).count < 2 { return false }
            if old.part(i)?.isBacking != true && next.part(j)?.isBacking != true {
                if j < latestMain && next.lines[latestMain].start > to.start + 0.25 { return false }
                latestMain = j
            }
        }
        return true
    }

    // Linear, bounded comparison of character trigrams. It tolerates real
    // punctuation, line breaks and syllable splits but rejects truncated or
    // unrelated bodies even when both services supply identical credits.
    private static func similar(_ before: [String], _ after: [String]) -> Bool {
        guard before.reduce(0, { $0 + $1.utf8.count }) <= 131_072,
              after.reduce(0, { $0 + $1.utf8.count }) <= 131_072 else { return false }
        let a = LyricHit.key(before.joined()), b = LyricHit.key(after.joined())
        guard !a.isEmpty else { return false }
        if a == b { return true }
        let n = a.unicodeScalars.count, m = b.unicodeScalars.count
        guard min(n, m) >= 12, max(n, m) <= 65_536, 10 * m >= 9 * n else { return false }
        var counts: [UInt64: Int] = [:]
        func visit(_ value: String, _ apply: (UInt64) -> Void) {
            var key: UInt64 = 0
            for (index, scalar) in value.unicodeScalars.enumerated() {
                key = ((key & ((1 << 42) - 1)) << 21) | UInt64(scalar.value)
                if index >= 2 { apply(key) }
            }
        }
        visit(a) { counts[$0, default: 0] += 1 }
        var overlap = 0
        visit(b) { key in
            if let count = counts[key], count > 0 {
                counts[key] = count - 1
                overlap += 1
            }
        }
        return Double(2 * overlap) >= 0.86 * Double(n + m - 4)
    }
}

extension LyricSearch {
    // At most four HTTP transfers. Use the existing serial transport and
    // service backoffs. A known RED recording can only refresh its own ISRC.
    func improvement(over old: LyricSelection, query: TrackQuery) async throws -> LyricSelection? {
        guard old.mayImprove, old.saved.hit.matches(query) else { return nil }
        if old.saved.hit.source == .red {
            let revised = try await load(old.saved.hit, query: query, manual: false)
            return revised.improves(old, query: query) ? revised : nil
        }
        var consumed = 0
        do {
            var attempts = [query]
            if let compact = vocalQuery(query) ?? query.variants.dropFirst().first,
               compact.keywords != query.keywords { attempts.append(compact) }
            // Keep the original and compact searches in order. With both
            // empty the last spelling can still fit one RED hit and TTML
            // within the existing four-transfer refresh budget.
            if let joined = query.joinedApostrophe, !attempts.contains(where: { $0.keywords == joined.keywords }) {
                attempts.append(joined)
            }
            for attempt in attempts {
                consumed += 1
                let hits = try await candidates(attempt, from: .red).filter { $0.matches(query) }
                if hits.isEmpty { continue }
                var seen = Set<String>()
                for hit in hits where consumed < 4 && seen.count < 2 {
                    guard let id = hit.isrc, seen.insert(id).inserted else { continue }
                    consumed += 1
                    let revised = try await load(hit, query: query, manual: false)
                    if revised.improves(old, query: query) { return revised }
                }
                break
            }
        } catch LookupFailure.missing {
            // A missing TTML can still leave a local line-only LRCLIB
            // record eligible for a newly published word document.
        }
        // LRCLIB cannot add vocal attribution to an existing score.
        if case let .timed(score) = old.lyrics, score.wordCoverage == 1 || score.hasVocalRoles { return nil }
        guard consumed < 4 else { return nil }
        let records = try await candidates(query, from: .lib)
        for hit in records where hit.matches(query) {
            let revised = try await load(hit, query: query, manual: false)
            if revised.improves(old, query: query) { return revised }
        }
        return nil
    }
}
