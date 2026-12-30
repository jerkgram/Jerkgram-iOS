import Foundation

struct PlaybackClock {
    let timestamp: Double
    let generation: Double
    let rate: Double
    let duration: Double
    let playing: Bool

    func position(at hostTime: Double) -> Double {
        guard timestamp.isFinite, duration.isFinite, duration > 0 else { return 0 }
        let extrapolate = playing && generation.isFinite && generation > 0 && rate.isFinite && rate > 0 && hostTime.isFinite
        let elapsed = extrapolate ? max(0, hostTime - generation) * rate : 0
        return min(duration, max(0, timestamp + elapsed))
    }

    // Route latency is wall-clock time. All cues are in media seconds.
    func audiblePosition(at hostTime: Double, latency: Double) -> Double {
        let position = position(at: hostTime)
        guard playing, generation > 0, rate.isFinite, rate > 0, latency.isFinite, latency > 0 else { return position }
        return max(0, position - latency * rate)
    }
}

struct LyricLine: Equatable {
    struct Word: Equatable {
        let start: Double
        let end: Double?
        let range: NSRange
    }

    let text: String
    let start: Double
    var end: Double?
    var words: [Word] = []

    // Only a fully validated source line may have a timed prefix. The suffix
    // remains legible but receives no synthetic time outside the audio.
    private(set) var clippedPrefix = false
    var hasTimedWords: Bool { clippedPrefix || completeWords }

    fileprivate mutating func clip(at duration: Double) {
        if let end, end > duration { self.end = duration }
        let count = words.count
        words = words.prefix { $0.start < duration }.map { word in
            Word(start: word.start, end: word.end.map { min($0, duration) }, range: word.range)
        }
        clippedPrefix = !words.isEmpty && count > words.count
    }

    // Decorative punctuation, whitespace and symbols may be outside spans,
    // but no lexical content may disappear between or around the timed words.
    var completeWords: Bool {
        guard !words.isEmpty else { return false }
        var cursor = text.startIndex
        var last = -Double.infinity
        let limit = end ?? .infinity
        for word in words {
            guard word.start.isFinite, word.start >= start, word.start < limit,
                  word.start >= last, word.end.map({ $0 > word.start && $0 <= limit }) ?? true,
                  word.range.length > 0, let span = Range(word.range, in: text),
                  span.lowerBound >= cursor,
                  !text[cursor..<span.lowerBound].contains(where: { $0.isLetter || $0.isNumber }) else { return false }
            cursor = span.upperBound
            last = word.start
        }
        return !text[cursor...].contains(where: { $0.isLetter || $0.isNumber })
    }

    // Display crops may only rebase existing spans. The missing suffix
    // remains untimed, including after a singer change in the final row.
    func displaySlice(_ textRange: NSRange, words indices: Range<Int>, begin: Double, stop: Double) -> LyricLine? {
        guard let span = Range(textRange, in: text), !indices.isEmpty else { return nil }
        var result = LyricLine(text: String(text[span]), start: begin, end: stop)
        for i in indices {
            let range = NSIntersectionRange(textRange, words[i].range)
            guard range.length > 0 else { return nil }
            let local = NSRange(location: range.location - textRange.location, length: range.length)
            guard Range(local, in: result.text) != nil else { return nil }
            result.words.append(Word(start: words[i].start, end: wordEnd(i), range: local))
        }
        result.clippedPrefix = clippedPrefix && indices.upperBound == words.count
        return result.hasTimedWords ? result : nil
    }

    func wordEnd(_ index: Int) -> Double {
        if let stop = words[index].end { return stop }
        let start = words[index].start
        return words[(index + 1)...].first { $0.start > start }?.start ?? end ?? .infinity
    }

    func activeWord(at time: Double) -> NSRange? {
        guard let i = words.indices.last(where: { words[$0].start <= time && time < wordEnd($0) }) else { return nil }
        return words[i].range
    }
}

struct Score: Equatable {
    enum Format: Int { case lrc = 1, lyricsfile, ttml }

    // Counts and flags are sufficient for diagnostics. Never log the payload.
    struct Issues: OptionSet {
        let rawValue: Int
        static let whitespace = Issues(rawValue: 1)
        static let damagedRow = Issues(rawValue: 2)
        static let clipped = Issues(rawValue: 4)
        static let rejectedDocument = Issues(rawValue: 8)
        static let usedLRC = Issues(rawValue: 16)
    }
    private(set) var format: Format = .lrc
    var issues: Issues = []
    let lines: [LyricLine]
    private(set) var parts: [TidePart] = []
    private var lastEnds: [Double] = []
    private(set) var vocalArrangement = TideVocalArrangement()
    var primary: String? { vocalArrangement.primary }
    private(set) var incomplete = false
    fileprivate(set) var lyricsfileDuration: Double?
    var wordCoverage: Double {
        let main = lines.indices.filter { part($0)?.isBacking != true && !lines[$0].text.isEmpty }
        guard !main.isEmpty else { return 0 }
        return Double(main.filter { lines[$0].hasTimedWords }.count) / Double(main.count)
    }

    init?(parts: [TidePart], duration: Double) {
        guard duration.isFinite, duration > 0 else { return nil }
        format = .ttml
        var valid: [TidePart] = []
        valid.reserveCapacity(parts.count)
        for part in parts {
            if part.whitespace { issues.insert(.whitespace) }
            if part.incomplete { issues.insert(.damagedRow) }
            var line = part.line
            guard line.start < duration else { issues.insert(.clipped); continue }
            if (line.end ?? 0) > duration || (line.words.last?.start ?? 0) >= duration {
                issues.insert(.clipped)
                line.clip(at: duration)
                var clipped = part
                clipped.line = line
                clipped.wordSingers = Array(part.wordSingers.prefix(line.words.count))
                valid.append(clipped)
            } else {
                valid.append(part)
            }
        }
        guard valid.contains(where: { !$0.isBacking && !$0.line.text.isEmpty }) else { return nil }
        incomplete = valid.count != parts.count || issues.contains(.damagedRow) || valid.contains { $0.line.clippedPrefix }
        vocalArrangement = TideVocalArrangement(&valid)
        self.parts = valid
        lines = valid.map(\.line)
        var last = 0.0
        for line in lines {
            last = max(last, line.end ?? line.start)
            lastEnds.append(last)
        }
    }

    func projecting(_ parts: [TidePart], duration: Double) -> Score {
        guard var result = Score(parts: parts, duration: duration) else { return self }
        result.issues.formUnion(issues)
        result.incomplete = incomplete || result.incomplete
        return result
    }

    // Lyricsfile keeps one row per entry. Equal starts are separate voices.
    // Infer only missing ends and never cut through an explicitly timed word.
    init?(lyricsfile input: [LyricLine], duration: Double, incomplete: Bool) {
        guard duration.isFinite, duration > 0 else { return nil }
        var sorted = input.filter { $0.start.isFinite && $0.start >= 0 && $0.start < duration }
            .sorted { $0.start < $1.start }
        guard sorted.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        var next = duration
        var lost = incomplete
        for i in sorted.indices.reversed() {
            var line = sorted[i]
            if i + 1 < sorted.count, sorted[i + 1].start > line.start {
                next = sorted[i + 1].start
            }
            if let end = line.end, !end.isFinite || end <= line.start {
                line.end = nil
                lost = true
            }
            if line.end == nil {
                let latest = line.words.compactMap(\.end).max() ?? 0
                let lastStart = line.words.last?.start ?? line.start
                // If the final word has no end and overlaps the next cue,
                // validate the whole source before applying the audio limit.
                if lastStart < next || lastStart < latest {
                    line.end = max(next, latest)
                } else if lastStart < duration {
                    // An overlapping voice may begin before this word. Use
                    // the first distinct cue after it, not the end of the file.
                    var lo = i + 1, hi = sorted.count
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        if sorted[mid].start <= lastStart { lo = mid + 1 }
                        else { hi = mid }
                    }
                    line.end = lo < sorted.count ? sorted[lo].start : duration
                }
            }
            if !line.words.isEmpty && !line.completeWords {
                line.words = []
                lost = true
            }
            if line.end == nil { line.end = duration }
            sorted[i] = line
        }
        let lanes = sorted.map { TidePart(line: $0, singer: nil, isBacking: false, wordSingers: []) }
        self.init(parts: lanes, duration: duration)
        format = .lyricsfile
        if sorted.count != input.count { issues.insert(.clipped) }
        if lost { issues.insert(.damagedRow) }
        self.incomplete = self.incomplete || lost || sorted.count != input.count
    }

    func part(_ index: Int) -> TidePart? {
        parts.indices.contains(index) ? parts[index] : nil
    }

    init?(_ input: [LyricLine], duration: Double) {
        guard duration.isFinite, duration > 0, input.count <= 2000 else { return nil }
        let ordered = input.filter { $0.start.isFinite && $0.start >= 0 && $0.start < duration }
            .sorted { $0.start < $1.start }
        var result: [LyricLine] = []
        for var line in ordered {
            guard line.text.utf8.count <= 2048 else { return nil }
            if let last = result.last, last.start == line.start {
                if line.text.isEmpty || last.text == line.text { continue }
                if !last.text.isEmpty {
                    line = LyricLine(text: last.text + "\n" + line.text, start: line.start)
                    guard line.text.utf8.count <= 2048 else { return nil }
                }
                result.removeLast()
            }
            result.append(line)
        }
        guard result.contains(where: { !$0.text.isEmpty }) else { return nil }
        for i in result.indices {
            let next = i + 1 < result.count ? result[i + 1].start : duration
            let end = result[i].end ?? next
            guard end.isFinite, end > result[i].start else { return nil }
            result[i].end = min(end, next)
            if let last = result[i].words.last, last.start >= min(end, next) {
                result[i].words = []
            }
        }
        lines = result
    }

    // Half-open intervals also represent silent gaps. The mini only wakes at a boundary.
    func cue(at time: Double) -> (index: Int?, next: Double?) {
        let state = voices(at: time)
        return (state.index, state.next)
    }

    func voices(at time: Double) -> (index: Int?, active: [Int], next: Double?) {
        guard time.isFinite else { return (nil, [], nil) }
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        var next = lo < lines.count ? lines[lo].start : Double.infinity
        var active: [Int] = []
        var cursor = lo
        while cursor > 0 {
            cursor -= 1
            if !lastEnds.isEmpty && lastEnds[cursor] <= time { break }
            let line = lines[cursor]
            if let end = line.end, time < end, !line.text.isEmpty {
                active.append(cursor)
                next = min(next, end)
            }
            if parts.isEmpty { break }
        }
        let focus = active.first(where: { part($0)?.isBacking != true }) ?? active.first
        return (focus, active, next.isFinite ? next : nil)
    }

    func destination(row: Int, shift: Double, duration: Double) -> Double? {
        guard lines.indices.contains(row), !lines[row].text.isEmpty, shift.isFinite,
              duration.isFinite, duration > 0 else { return nil }
        let target = max(0, lines[row].start - shift)
        // Do not skip to the next track for a cue shifted outside the audio.
        guard target < duration, (lines[row].end ?? duration) > shift else { return nil }
        return target
    }

    static func lrc(_ source: String, duration: Double) -> Score? {
        guard source.utf8.count <= 262144 else { return nil }
        let rows = source.components(separatedBy: .newlines)
        // Offset tags can follow the last cue. Apply in integer milliseconds
        // before conversion so the track end remains a strict half-open bound.
        var offset = 0
        var result: [(text: String, ms: Int)] = []
        for row in rows {
            var tail = row.trimmingCharacters(in: .whitespaces)[...]
            if tail.hasPrefix("[offset:"), tail.last == "]", let ms = Int(tail.dropFirst(8).dropLast()),
               (-60000...60000).contains(ms) {
                offset = ms
                continue
            }
            var markers: [Int] = []
            while tail.first == "[", let end = tail.firstIndex(of: "]") {
                let tag = tail[tail.index(after: tail.startIndex)..<end]
                let remainder = tail[tail.index(after: end)...]
                let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, (1...3).contains(parts[0].count), parts[0].allSatisfy(\.isNumber),
                      let minute = Int(parts[0]) else { break }
                let s = parts[1].split(separator: ".", omittingEmptySubsequences: false)
                guard s.count <= 2, s[0].count == 2, s[0].allSatisfy(\.isNumber),
                      s.count == 1 || ((1...3).contains(s[1].count) && s[1].allSatisfy(\.isNumber)),
                      let seconds = Int(s[0]), seconds < 60 else { break }
                var fraction = 0
                if s.count == 2 {
                    guard let units = Int(s[1]) else { break }
                    fraction = units * [100, 10, 1][s[1].count - 1]
                }
                tail = remainder
                markers.append((60 * minute + seconds) * 1000 + fraction)
                if markers.count > 64 { return nil }
            }
            guard !markers.isEmpty else { continue }
            let text = tail.trimmingCharacters(in: .whitespaces)
            for time in markers {
                result.append((text, time))
                if result.count > 2000 { return nil }
            }
        }
        return Score(result.map { LyricLine(text: $0.text, start: Double(max(0, $0.ms - offset)) / 1000) }, duration: duration)
    }
}

// Only LRCLIB's block sequence representation, not a general YAML interpreter.
// Reject unsupported scalars, aliases, offsets and layouts. Keep the LRC fallback independent.
enum WordDocument {
    private struct Entry {
        let text: String
        var start: Int?
        var end: Int?
        var words: [Entry] = []
        var invalidStart = false
        var invalidEnd = false

        mutating func time(starting: Bool, value: Int?) {
            let time = value.flatMap { (0...3600000).contains($0) ? $0 : nil }
            if starting {
                guard start == nil, !invalidStart, let time else { invalidStart = true; return }
                start = time
            } else {
                guard end == nil, !invalidEnd, let time else { invalidEnd = true; end = nil; return }
                end = time
            }
        }
    }

    private static func scalar(_ input: String) -> String? {
        if input.hasPrefix("\"") { return try? JSONDecoder().decode(String.self, from: Data(input.utf8)) }
        if input.hasPrefix("'") {
            guard input.count >= 2, input.last == "'" else { return nil }
            let content = input.dropFirst().dropLast()
            guard !content.replacingOccurrences(of: "''", with: "").contains("'") else { return nil }
            return content.replacingOccurrences(of: "''", with: "'")
        }
        guard let first = input.first, !"|>&*!{[%#".contains(first) else { return nil }
        if input.utf8.contains(32), input.hasPrefix("- ") || input.hasPrefix("? ")
            || input.contains(": ") || input.contains(" #") { return nil }
        return input
    }

    private static func text(_ body: Substring) -> String? {
        let value = body.dropFirst(8)
        if value.first?.isWhitespace == true || value.last?.isWhitespace == true {
            let raw = value.trimmingCharacters(in: .whitespaces)
            return raw.isEmpty ? "" : scalar(raw)
        }
        return value.isEmpty ? "" : scalar(String(value))
    }

    static func parse(_ yaml: String, duration: Double, expected: TrackQuery? = nil, manual: Bool = false) -> Score? {
        guard yaml.utf8.count <= 524288 else { return nil }
        let rows = yaml.components(separatedBy: .newlines)
        guard let start = rows.firstIndex(of: "lines:"),
              ["version: '1.0'", "version: \"1.0\"", "version: 1.0"].contains(rows.first ?? ""),
              !rows[..<start].contains(where: { $0.contains("offset_ms:") }) else { return nil }
        let header = rows[1..<start].filter { !$0.isEmpty }
        var metadata: [String: String] = [:]
        if header.first == "metadata:" {
            for field in header.dropFirst() {
                let pair = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard field.hasPrefix("  "), field.dropFirst(2).first?.isWhitespace == false,
                      pair.count == 2 else { return nil }
                // Decode quoted keys before checking uniqueness. Reject YAML
                // merges, aliases and unrecognized complex key syntax.
                let rawKey = pair[0].trimmingCharacters(in: .whitespaces)
                guard let key = scalar(rawKey), !key.isEmpty, key != "offset_ms",
                      key.utf8.allSatisfy({ (97...122).contains($0) || (65...90).contains($0)
                          || (48...57).contains($0) || $0 == 95 || $0 == 45 }),
                      metadata[key] == nil else { return nil }
                let value = pair[1].trimmingCharacters(in: .whitespaces)
                guard value.isEmpty || scalar(value) != nil else { return nil }
                metadata[key] = value
            }
        } else if !header.isEmpty { return nil }
        var innerDuration: Double?
        if let expected {
            guard let name = metadata["title"].flatMap(scalar),
                  let artist = metadata["artist"].flatMap(scalar),
                  LyricHit.key(name) == LyricHit.key(expected.title),
                  LyricHit.key(artist) == LyricHit.key(expected.artist),
                  metadata["instrumental"].flatMap(scalar)?.lowercased() != "true" else { return nil }
            if let value = metadata["duration_ms"] {
                guard let ms = Int(value), ms > 0 else { return nil }
                let seconds = Double(ms) / 1000
                // The record is not a new origin for a second tolerance window.
                guard TrackQuery.compatible(seconds, expected.duration),
                      manual || TrackQuery.compatible(seconds, duration) else { return nil }
                innerDuration = seconds
            }
        }
        // LRCLIB emits both indentless and indented block sequences.
        // Keep the relative depth of each field, so a word's clocks cannot
        // overwrite its parent cue. Never infer indentation by trimming all rows.
        var entries: [Entry] = []
        var lineIndent: Int?
        var wordIndent: Int?
        var inWords = false
        var sawWords = false
        for row in rows.dropFirst(start + 1) where !row.isEmpty {
            if row.hasPrefix("plain:") { break }
            let body = row.drop(while: { $0 == " " })
            if body.isEmpty { continue }
            let depth = row.utf8.count - body.utf8.count
            let item = body.hasPrefix("- text: ") || body == "- text:"
            if lineIndent == nil {
                guard item, depth == 0 || depth == 2 else { return nil }
                lineIndent = depth
            }
            guard let base = lineIndent else { return nil }
            if item, depth == base {
                guard entries.count < 2000, let text = text(body),
                      text.utf8.count <= 2048 else { return nil }
                entries.append(Entry(text: text))
                inWords = false
                sawWords = false
                wordIndent = nil
                continue
            }
            guard let i = entries.indices.last else { return nil }
            if body == "words:", depth == base + 2, !sawWords {
                inWords = true
                sawWords = true
            } else if item, inWords {
                guard depth == base + 2 || depth == base + 4, wordIndent == nil || wordIndent == depth,
                      let text = text(body), text.utf8.count <= 2048, entries[i].words.count < 256 else { return nil }
                wordIndent = depth
                entries[i].words.append(Entry(text: text))
            } else {
                // Most rows are numeric clocks. Decode the normal case directly
                // from the slice, without splitting or bridging to NSString.
                let starting = body.hasPrefix("start_ms:")
                guard starting || body.hasPrefix("end_ms:") else { return nil }
                let raw = body.dropFirst(starting ? 9 : 7)
                var value = Int(raw.first == " " ? raw.dropFirst() : raw)
                if value == nil {
                    let token = raw.trimmingCharacters(in: .whitespaces)
                    guard token.isEmpty || scalar(token) != nil else { return nil }
                    value = Int(token)
                }
                if depth == base + 2 {
                    entries[i].time(starting: starting, value: value)
                    inWords = false
                } else if inWords, let wordIndent, depth == wordIndent + 2, let j = entries[i].words.indices.last {
                    entries[i].words[j].time(starting: starting, value: value)
                } else { return nil }
            }
        }
        var lost = false
        var whitespace = false
        var lines: [LyricLine] = []
        for entry in entries {
            guard let start = entry.start, !entry.invalidStart else { lost = true; continue }
            if entry.invalidEnd { lost = true }
            var line = LyricLine(text: entry.text, start: Double(start) / 1000, end: entry.end.map { Double($0) / 1000 })
            var cursor = entry.text.startIndex
            for word in entry.words {
                let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if token.isEmpty { whitespace = true; continue }
                guard !word.invalidStart, !word.invalidEnd, let time = word.start, time >= start,
                      Double(time) / 1000 >= (line.words.last?.start ?? -1),
                      (word.end ?? Int.max) > time,
                      let span = entry.text.range(of: token, range: cursor..<entry.text.endIndex) else {
                    line.words = []
                    lost = true
                    break
                }
                line.words.append(.init(start: Double(time) / 1000, end: word.end.map { Double($0) / 1000 },
                                        range: NSRange(span, in: entry.text)))
                cursor = span.upperBound
            }
            lines.append(line)
        }
        var score = Score(lyricsfile: lines, duration: duration, incomplete: lost)
        score?.lyricsfileDuration = innerDuration
        if whitespace { score?.issues.insert(.whitespace) }
        return score
    }
}

enum Lyrics: Equatable {
    case timed(Score)
    case plain([String])
    case instrumental
}

struct LabMotion {
    var bass = 0.0
    var level = 0.0
    var beat = 0.0

    mutating func step(dt: Double, bass: Double, level: Double, beat: Double) {
        func ease(_ previous: Double, _ value: Double) -> Double {
            let target = value.isFinite ? min(1, max(0, value)) : 0
            let seconds = dt.isFinite ? max(0, min(0.1, dt)) : 0
            return previous + (target - previous) * (1 - exp(-seconds / (target > previous ? 0.055 : 0.22)))
        }
        self.bass = ease(self.bass, bass)
        self.level = ease(self.level, level)
        // Syncopation can lock the estimated grid to a different subdivision.
        // Gate accents with the actual audio, including during silent breaks.
        let support = max(self.bass, self.level)
        self.beat = ease(self.beat, beat * support)
    }
}
