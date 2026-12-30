import Foundation

/// A display-only projection. Source paragraphs, choice and disk representation
/// remain intact. A singer change requires an explicit source span boundary.
extension Score {
    func forDisplay(duration: Double) -> Score {
        guard format == .ttml, hasVocalRoles, duration.isFinite, duration > 0 else { return self }
        var result: [TidePart] = []
        var changed = false
        for source in parts {
            let part = source.withoutBackingDelimiters() ?? source
            if part.line.text != source.line.text { changed = true }
            guard let runs = part.phrases() else {
                result.append(part)
                continue
            }
            guard result.count + runs.count <= 2500 else { return self }
            changed = true
            result.append(contentsOf: runs)
        }
        guard changed, result.count <= 2500 else { return self }
        // A later word can start after the next paragraph's first syllable.
        result.sort {
            if $0.line.start == $1.line.start { return !$0.isBacking && $1.isBacking }
            return $0.line.start < $1.line.start
        }
        return projecting(result, duration: duration)
    }
}

private extension TidePart {
    // Only explicit background parts use the compact backing style.
    // Leave ordinary LRC, inner punctuation and ambiguous pairs intact.
    func withoutBackingDelimiters() -> TidePart? {
        guard isBacking, let stop = line.end else { return nil }
        let text = line.text, trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "(", trimmed.last == ")", trimmed.count > 2,
              let range = text.range(of: trimmed, options: .literal) else { return nil }
        let inside = text.index(after: range.lowerBound)..<text.index(before: range.upperBound)
        let content = text[inside]
        guard !content.contains("("), !content.contains(")"),
              content.contains(where: { !$0.isWhitespace }) else { return nil }
        var copy = self
        if line.words.isEmpty {
            copy.line = LyricLine(text: String(content), start: line.start, end: stop)
        } else {
            guard let body = line.displaySlice(NSRange(inside, in: text), words: line.words.indices,
                                               begin: line.start, stop: stop) else { return nil }
            copy.line = body
        }
        return copy
    }

    func phrases() -> [TidePart]? {
        let words = line.words
        guard !words.isEmpty, wordSingers.count == words.count,
              wordSingers.contains(where: { $0 != nil && $0 != singer }),
              line.hasTimedWords else { return nil }
        var rows: [TidePart] = []
        var start = 0
        let text = line.text as NSString
        while start < words.count {
            let artist = wordSingers[start] ?? singer
            var stop = start + 1
            while stop < words.count && (wordSingers[stop] ?? singer) == artist { stop += 1 }
            let left = start == 0 ? 0 : words[start].range.location
            let right = stop == words.count ? text.length : words[stop].range.location
            // Preserve punctuation and spacing. Never cut a composed character,
            // and never invent a timestamp for an unmarked character.
            let span = NSRange(location: left, length: right - left)
            guard let end = (start..<stop).map({ line.wordEnd($0) }).max(), end.isFinite,
                  let slice = line.displaySlice(span, words: start..<stop, begin: words[start].start, stop: end)
                  else { return nil }
            var run = self
            run.singer = artist
            run.wordSingers = Array(wordSingers[start..<stop])
            run.line = slice
            rows.append(run)
            start = stop
        }
        return rows
    }
}

/// All dimensions are in points. The active baseline is independent of the
/// disappearing transport. Only the bottom of the reading window is revealed.
enum TideVerseLayout {
    static func margin(width: CGFloat) -> CGFloat { min(7, max(0, (width - 264) / 8)) }

    static func fontSize(width: CGFloat) -> CGFloat { min(32, max(25, width * 0.091)) }

    static func top(height: CGFloat) -> CGFloat { min(46, max(0, height * 0.105)) }

    // Dock animation changes the clipping mask, never the active voice.
    static func capacity(fixedHeight: CGFloat, top: CGFloat) -> CGFloat {
        max(44, fixedHeight - top - min(58, fixedHeight * 0.15))
    }

    static func inset(_ lane: TideVocalLane, width: CGFloat, backing: Bool) -> (x: CGFloat, width: CGFloat) {
        let margin = margin(width: width)
        let available = max(1, width - 2 * margin)
        let recess = min(backing ? 40 : 24, max(0, (available - 225) * 0.25))
        switch lane {
        case .additional: return (margin + recess, available - recess)
        case .leading: return (margin, available - recess)
        case .trailing: return (margin + recess, available - recess)
        case .ensemble, .natural: return (margin, available)
        }
    }

    static func height(ink: CGFloat, backing: Bool, followedByBacking: Bool) -> CGFloat {
        max(44, ceil(ink) + (backing ? 10 : (followedByBacking ? 12 : 24)))
    }

    static func separation(_ i: Int, anchor: Int, active: [Int], parent: Int?, browsing: Bool, upcoming: Double? = nil) -> Int {
        // Reveal an upcoming harmony in sharp, dim ink while its parent
        // sings. Its independent mask still waits for the authored cue.
        if browsing || active.contains(i) || (parent.map { active.contains($0) } ?? false) { return 0 }
        // Let the distance spring sharpen the entering voice before its
        // first syllable. No early activation, word progress or seek.
        if let upcoming, upcoming > 0, upcoming <= 0.20 { return 0 }
        return min(5, active.lazy.map { abs($0 - i) }.min() ?? abs(anchor - i) + 1)
    }

    static func phraseAnchor(_ index: Int, score: Score?, active: [Int], frames: [CGRect], available: CGFloat) -> Int {
        // Keep a short response in context after the lead releases. A later
        // independent lead still takes the camera when it needs the space.
        guard let parent = score?.backingParent(index), parent < index, active.contains(index),
              frames[index].maxY - frames[parent].minY <= available else { return index }
        return parent
    }

    static func anchor(_ index: Int, active: [Int], preferred: Int?, frames: [CGRect], available: CGFloat) -> Int {
        guard let preferred, frames.indices.contains(preferred), active.contains(preferred) else { return index }
        if preferred < index || frames[preferred].maxY - frames[index].minY > max(44, available) {
            return preferred
        }
        return index
    }

    static func dotsX(width: CGFloat, lane: TideVocalLane) -> CGFloat {
        let left = margin(width: width) + 5
        switch lane {
        case .additional: return left + min(24, max(0, (width - 2 * margin(width: width) - 225) * 0.25))
        case .trailing: return max(left, width - left - 36)
        case .ensemble: return max(left, width / 2 - 18)
        default: return left
        }
    }
}
