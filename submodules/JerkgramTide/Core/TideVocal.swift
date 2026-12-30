import Foundation

/// Layout is derived exclusively from the document's declared performers.
/// A group is identified by its TTML type or an explicit list of agent IDs.
/// A third named soloist is not a group, and an unnamed line is never a duet.
enum TideVocalLane: Equatable {
    case natural, leading, trailing, ensemble, additional
}

struct TideVocalArrangement: Equatable {
    private(set) var primary: String?
    private var secondary: String?
    private var groups = Set<String>()
    private var parents: [Int: Int] = [:]
    private(set) var hasRoles = false

    init() {}

    init(_ parts: inout [TidePart]) {
        guard parts.contains(where: { $0.singer != nil || $0.isBacking || !$0.wordSingers.isEmpty }) else { return }
        var leads: [Int: [Int]] = [:]
        for (i, part) in parts.enumerated() {
            if !part.groupSingers.isEmpty && groups != part.groupSingers {
                groups.formUnion(part.groupSingers)
            }
            if let source = part.sourceParagraph, !part.isBacking {
                leads[source, default: []].append(i)
            }
        }
        for part in parts {
            guard !part.isBacking else { hasRoles = true; continue }
            register(part.singer)
            // Partial attribution is meaningful. Never apply the first
            // named voice to unmarked words in the same paragraph.
            if part.singer == nil && part.wordSingers.contains(where: { $0 != nil }) { hasRoles = true }
            if secondary == nil || !hasRoles {
                for singer in part.wordSingers { register(singer) }
            }
        }
        // Preserve the main performers' lanes if a backing singer is also
        // declared. A backing-only declaration must never become primary.
        if primary != nil && secondary == nil {
            for part in parts where part.isBacking {
                register(part.singer)
                for singer in part.wordSingers { register(singer) }
            }
        }
        for i in parts.indices {
            let part = parts[i]
            parts[i].lane = lane(of: part.singer)
            if part.isBacking, let paragraph = part.sourceParagraph, let siblings = leads[paragraph] {
                // A backing span can start before its lead, or under a second
                // lead. Only link to the same explicit source paragraph.
                parents[i] = siblings.last { parts[$0].line.start <= part.line.start } ?? siblings.first
            }
        }
    }

    private mutating func register(_ singer: String?) {
        guard let singer else { return }
        if groups.contains(singer) || singer.contains(" ") {
            hasRoles = true
        } else if primary == nil {
            primary = singer
        } else if primary != singer && secondary == nil {
            secondary = singer
            hasRoles = true
        }
    }

    func lane(of singer: String?) -> TideVocalLane {
        guard let singer else { return .natural }
        if groups.contains(singer) || singer.contains(" ") { return .ensemble }
        if singer == primary { return .leading }
        if singer == secondary { return .trailing }
        return primary == nil ? .natural : .additional
    }

    func parent(of index: Int) -> Int? { parents[index] }
}

extension Score {
    var hasVocalRoles: Bool { vocalArrangement.hasRoles }

    func lane(_ index: Int) -> TideVocalLane { part(index)?.lane ?? .natural }

    func backingParent(_ index: Int) -> Int? { vocalArrangement.parent(of: index) }

    func wordLane(row: Int, word: Int) -> TideVocalLane {
        guard let part = part(row), part.line.words.indices.contains(word) else { return .natural }
        guard part.wordSingers.indices.contains(word), let singer = part.wordSingers[word] else { return part.lane }
        return vocalArrangement.lane(of: singer)
    }
}
