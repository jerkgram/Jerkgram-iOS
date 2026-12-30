import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Parser for Apple-style timed paragraphs. Independent vocal lanes
/// are kept separate from the LRC handling of coincident lines.
struct TidePart: Equatable {
    var line: LyricLine
    var singer: String?
    let isBacking: Bool
    var wordSingers: [String?]
    var incomplete = false
    var whitespace = false
    var sourceParagraph: Int?
    var groupSingers = Set<String>()
    var lane: TideVocalLane = .natural
}

final class TideTTML: NSObject, XMLParserDelegate {
    // XMLParser may split text at entity, CDATA or element boundaries. A
    // parent clock belongs to a single performer only when all its visible
    // fragments agree. An unlabelled fragment counts as an unknown voice.
    private enum Attribution {
        case empty, uniform(String?), mixed

        mutating func include(_ singer: String?) {
            switch self {
            case .empty: self = .uniform(singer)
            case let .uniform(previous) where previous != singer: self = .mixed
            default: break
            }
        }

        var singer: String? {
            if case let .uniform(value) = self { return value }
            return nil
        }
    }

    private final class Phrase {
        var text = ""
        var words = [LyricLine.Word]()
        var singers = [String?]()
        var start: Double?
        var end: Double?
        var attribution = Attribution.empty
        var inheritedStart: Double?
        var inheritedEnd: Double?
        var backing = false
        var whitespace = false
        var hasTimedSpan = false
        var backingStart = Double.infinity
        var backingEnd = -Double.infinity
        struct Span {
            let depth: Int
            let offset: Int
            let priorWords: Int
            let start: Double
            let end: Double
            var attribution = Attribution.empty
        }
        var spans = [Span]()
        var depth = 0
    }

    private struct Scope {
        var singer: String?
        var backing = false
        // An enclosing span can supply either edge of a backing interval.
        // Keep this separate from timed words of the main voice.
        var spanStart: Double?
        var spanEnd: Double?
        var timedContainer = false

        enum Namespace: String {
            case metadata = "http://www.w3.org/ns/ttml#metadata"
            case styling = "http://www.w3.org/ns/ttml#styling"
        }
        // Prefixes are scoped to one subtree. Assigning nil removes a
        // binding when a previously recognised prefix is redeclared.
        var bindings: [String: Namespace] = [:]

        mutating func bind(_ attributes: [String: String]) -> Bool {
            for (key, uri) in attributes where key == "xmlns" || key.hasPrefix("xmlns:") {
                bindings[String(key.dropFirst(6))] = Namespace(rawValue: uri)
                guard bindings.count <= 128 else { return false }
            }
            return true
        }

        func namespace(of qualifiedName: String) -> Namespace? {
            guard let colon = qualifiedName.firstIndex(of: ":") else { return bindings[""] }
            return bindings[String(qualifiedName[..<colon])]
        }

        func attribute(_ local: String, in attributes: [String: String], from expected: Namespace) -> String? {
            let suffix = ":" + local
            for (key, value) in attributes where key.hasSuffix(suffix) && namespace(of: key) == expected {
                return value
            }
            // XML's default namespace never applies to attributes. Support
            // the older unqualified agent and role fields explicitly.
            return expected == .metadata ? attributes[local] : nil
        }
    }

    private var depth = 0
    private var body = false
    private var skip = 0
    private var scopes = [Scope]()
    private var groups = Set<String>()
    private var paragraph = 0
    private var phrases = [Phrase]()
    private var entries = [TidePart]()
    private var failed = false
    private var droppedText = false
    private var phrase: Phrase? { phrases.last }

    static func parse(_ data: Data) -> [TidePart]? {
        guard data.count <= 1_048_576, let xml = String(data: data, encoding: .utf8),
              !xml.contains("\u{0}"), !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return nil }
        let reader = TideTTML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.failed, reader.depth == 0, !reader.entries.isEmpty else { return nil }
        if reader.droppedText { reader.entries[0].incomplete = true }
        return reader.entries.sorted { a, b in
            if a.line.start == b.line.start { return !a.isBacking && b.isBacking }
            return a.line.start < b.line.start
        }
    }

    static func seconds(_ value: String?) -> Double? {
        guard var value, !value.isEmpty, value.count <= 24 else { return nil }
        let ms = value.hasSuffix("ms")
        if ms { value.removeLast(2) } else if value.hasSuffix("s") { value.removeLast() }
        let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count), !ms || pieces.count == 1 else { return nil }
        // Parse the fractional part once, after combining whole seconds.
        // 1:01.154, 61.154s and 61154ms must compare exactly at cue boundaries.
        var whole = 0
        for (i, piece) in pieces.enumerated() {
            guard piece.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
            if i < pieces.count - 1 {
                guard let units = Int(piece), (0...1440).contains(units), i == 0 || units < 60 else { return nil }
                whole = (whole + units) * 60
                continue
            }
            guard let seconds = Double(piece), i == 0 || seconds < 60 else { return nil }
            let result: Double?
            if ms {
                result = Double(String(piece) + "e-3")
            } else if whole > 0 {
                let digits = piece.prefix { $0 != "." }
                guard let units = Int(digits.isEmpty ? "0" : digits) else { return nil }
                result = Double(String(whole + units) + piece.dropFirst(digits.count))
            } else {
                result = seconds
            }
            guard let result, result.isFinite, (0...86400).contains(result) else { return nil }
            return result
        }
        return nil
    }

    private func reject(_ parser: XMLParser) {
        failed = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes a: [String: String] = [:]) {
        depth += 1
        guard depth <= 32, entries.count < 2500 else { reject(parser); return }
        var scope = scopes.last ?? Scope()
        guard scope.bind(a) else { reject(parser); return }
        let roles = scope.attribute("role", in: a, from: .metadata)?.split(whereSeparator: { $0.isWhitespace }) ?? []
        let isBacking = roles.contains("x-bg")
        if let agent = scope.attribute("agent", in: a, from: .metadata) {
            // XML IDREFS may contain several simultaneous agents. Keep their
            // IDs intact, never turn a pair of voices into one soloist.
            let ids = agent.split(whereSeparator: { $0.isWhitespace })
            guard ids.count <= 32, agent.utf8.count <= 512 else { reject(parser); return }
            var seen = Set<Substring>()
            scope.singer = ids.isEmpty ? nil : ids.filter { seen.insert($0).inserted }.joined(separator: " ")
        }
        if isBacking { scope.backing = true }
        let tag = name.split(separator: ":").last
        let isPhrase = tag == "p" || (tag == "span" && isBacking && phrase != nil)
        let timed = isPhrase || (tag == "span" && phrase != nil)
        let begin = timed ? Self.seconds(a["begin"]) : nil
        let end = timed ? Self.seconds(a["end"]) : nil
        if isPhrase {
            scope.timedContainer = false
            scope.spanStart = nil
            scope.spanEnd = nil
        } else if timed, a["begin"] != nil || a["end"] != nil {
            scope.timedContainer = true
            if let begin { scope.spanStart = begin }
            if let end { scope.spanEnd = end }
        }
        scopes.append(scope)
        guard skip == 0 else { return }
        if depth == 1, tag != "tt" { reject(parser); return }
        if !body, tag == "agent", scope.namespace(of: name) == .metadata,
           a["type"] == "group", let id = a["xml:id"] ?? a["id"] {
            guard groups.count < 256, id.utf8.count <= 512 else { reject(parser); return }
            groups.insert(id)
        }
        if tag == "body" { body = true; return }
        guard body else { return }
        if roles.contains("x-translation") || roles.contains("x-roman") || roles.contains("x-romanization")
            || scope.attribute("ruby", in: a, from: .styling) == "text" {
            skip = depth
            return
        }
        if tag == "br" {
            self.parser(parser, foundCharacters: "\n")
        } else if isPhrase {
            if tag == "p" {
                guard phrases.isEmpty else { reject(parser); return }
                paragraph += 1
            }
            let current = Phrase()
            current.backing = scope.backing
            current.start = begin
            current.end = end
            if tag == "span" {
                let parent = scopes[scopes.count - 2]
                current.inheritedStart = parent.spanStart ?? phrase?.start ?? phrase?.inheritedStart
                current.inheritedEnd = parent.spanEnd ?? phrase?.end ?? phrase?.inheritedEnd
            }
            current.depth = depth
            phrases.append(current)
        } else if tag == "span", let current = phrase, let begin, let end, end > begin {
            current.spans.append(.init(depth: depth, offset: current.text.utf16.count, priorWords: current.words.count,
                                       start: begin, end: end))
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard skip == 0, phrase != nil else { return }
        guard let value = String(data: data, encoding: .utf8) else { reject(parser); return }
        self.parser(parser, foundCharacters: value)
    }

    private func isBackingDelimiter(_ text: String, in phrase: Phrase) -> Bool {
        phrase.backing && text.allSatisfy { $0.isWhitespace || $0 == "(" || $0 == ")" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard skip == 0, let current = phrase else { return }
        guard current.text.utf8.count + string.utf8.count <= 4096 else { reject(parser); return }
        current.text += string
        guard string.contains(where: { !$0.isWhitespace }) else { return }
        // Parentheses often belong to the lead's XML scope, while the
        // actual backing text is attributed inside a nested span.
        if isBackingDelimiter(string, in: current) { return }
        if scopes.last?.timedContainer == true { current.hasTimedSpan = true }
        let singer = scopes.last?.singer
        current.attribution.include(singer)
        if let i = current.spans.indices.last {
            current.spans[i].attribution.include(singer)
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard depth > 0, !scopes.isEmpty else { reject(parser); return }
        defer { depth -= 1; scopes.removeLast() }
        if skip > 0 {
            if depth == skip { skip = 0 }
            return
        }
        let tag = name.split(separator: ":").last
        if tag == "body" { body = false; return }
        guard body, let current = phrase else { return }
        if tag == "span", let span = current.spans.last, depth == span.depth {
            current.spans.removeLast()
            let count = current.text.utf16.count - span.offset
            // Nested time-coded syllables own their individual intervals.
            // Their outer span is a timing container, never a duplicate word.
            if count > 0 && current.words.count == span.priorWords {
                let range = NSRange(location: span.offset, length: count)
                let token = (current.text as NSString).substring(with: range)
                if token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    current.whitespace = true
                } else if !isBackingDelimiter(token, in: current) {
                    guard current.words.count < 512 else { reject(parser); return }
                    current.words.append(.init(start: span.start, end: span.end, range: range))
                    current.singers.append(span.attribution.singer)
                }
            }
        }
        guard current.depth == depth else { return }
        phrases.removeLast()
        guard !current.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let first = current.words.map(\.start).min()
        let last = current.words.compactMap(\.end).max()
        // An untimed backing phrase can inherit the container's interval.
        // Never invent a separate per-word time or infer its singer from text.
        guard let start = current.start ?? first ?? current.inheritedStart,
              let end = current.end ?? last ?? current.inheritedEnd, start < end else {
            droppedText = true
            return
        }
        if current.backing, let parent = phrase {
            parent.backingStart = min(parent.backingStart, start)
            parent.backingEnd = max(parent.backingEnd, end)
        }
        let rangesFit = current.words.allSatisfy { $0.start >= start && ($0.end ?? end) <= end }
        let ordered = zip(current.words, current.words.dropFirst()).allSatisfy { $0.start <= $1.start }
        if rangesFit && !ordered, let parallel = parallelRuns(current) {
            guard entries.count + parallel.count <= 2500 else { reject(parser); return }
            entries.append(contentsOf: parallel)
            return
        }
        let valid = rangesFit && ordered
        var line = LyricLine(text: current.text, start: start, end: end, words: current.words)
        let incomplete = (current.hasTimedSpan || !current.words.isEmpty) && (!valid || !line.completeWords)
        if incomplete {
            line.words = []
        } else if let first, let last, current.backingStart < first || current.backingEnd > last {
            // In RED the paragraph envelope often includes the entire backing
            // tail. Only narrow a completely timed lead on sides where an
            // explicitly nested backing track extends beyond its own words.
            line = LyricLine(text: line.text, start: current.backingStart < first ? first : start,
                             end: current.backingEnd > last ? last : end, words: line.words)
        }
        var singer = current.attribution.singer
        if !incomplete, let first = current.singers.first, let first,
           current.singers.allSatisfy({ $0 == first }) { singer = first }
        guard entries.count < 2500 else { reject(parser); return }
        entries.append(TidePart(line: line, singer: singer, isBacking: current.backing,
                                wordSingers: incomplete ? [] : current.singers, incomplete: incomplete,
                                whitespace: current.whitespace, sourceParagraph: paragraph, groupSingers: groups))
    }

    // Some RED paragraphs contain two fully timed, overlapping sequences
    // concatenated in document order without a backing role. Keep both sets
    // of source clocks and agents. Never infer a different singer or x-bg.
    private func parallelRuns(_ current: Phrase) -> [TidePart]? {
        let words = current.words
        var starts = [0]
        for i in words.indices.dropFirst() where words[i].start < words[i - 1].start {
            starts.append(i)
        }
        guard starts.count <= 8 else { return nil }
        starts.append(words.count)
        let text = current.text as NSString
        var parts = [TidePart]()
        for (first, next) in zip(starts, starts.dropFirst()) {
            let from = first == 0 ? 0 : words[first].range.location
            let to = next == words.count ? text.length : words[next].range.location
            guard let stop = words[first..<next].compactMap(\.end).max(),
                  let range = Range(NSRange(location: from, length: to - from), in: current.text) else { return nil }
            let start = words[first].start
            let local = words[first..<next].map { word in
                LyricLine.Word(start: word.start, end: word.end,
                               range: NSRange(location: word.range.location - from, length: word.range.length))
            }
            let line = LyricLine(text: String(current.text[range]), start: start, end: stop, words: local)
            guard line.completeWords else { return nil }
            let singers = Array(current.singers[first..<next])
            let singer = singers.allSatisfy { $0 == singers[0] } ? singers[0] : nil
            if let previous = parts.last {
                // A lone bad clock must not create spurious vocal partitions.
                guard start < (previous.line.end ?? 0), stop > previous.line.start,
                      (local.count >= 2 && previous.line.words.count >= 2)
                       || (singer != nil && previous.singer != nil && singer != previous.singer) else { return nil }
            }
            parts.append(TidePart(line: line, singer: singer, isBacking: current.backing,
                                  wordSingers: singers, whitespace: current.whitespace,
                                  sourceParagraph: paragraph, groupSingers: groups))
        }
        return parts
    }
}
