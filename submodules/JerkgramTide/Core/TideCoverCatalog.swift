import Foundation

struct TideCoverCandidate: Equatable, Sendable {
    let id: String
    let artist: String
    let title: String
    let album: String
    let year: String
}

/// One authorized lookup. Never opens a document or consults
/// lyric permissions. Return editions to preview, never an assignment.
struct TideCoverCatalog: Sendable {
    private let http: TideCoverHTTP
    init(http: TideCoverHTTP = .shared) { self.http = http }

    private typealias Object = [String: Any]
    private struct Edition {
        let candidate: TideCoverCandidate
        let priority: Int
    }

    private struct Recording {
        let id: String
        let artist: String
        let title: String
        let priority: Int
        let editions: [Edition]
    }

    private static func clean(_ field: Any?) -> String? {
        guard let value = field as? String, (1...384).contains(value.utf8.count),
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              value.range(of: #"[\u202A-\u202E\u2066-\u2069]"#, options: .regularExpression) == nil else { return nil }
        return value
    }

    private static func marked(_ value: String, _ pattern: String = TideSongTags.version) -> Bool {
        value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func editions(_ rows: [Object], artist: String, title: String, score: Int) -> [Edition] {
        let live = #"\b(?:live|концерт|концертная)\b"#
        let studio = !marked(title, live)
        return rows.prefix(100).compactMap { row -> Edition? in
            guard let id = row["id"] as? String, TideCoverEndpoint.mbid(id),
                  let album = clean(row["title"]), let status = row["status"] as? String, status == "Official" else { return nil }
            let art = row["cover-art-archive"] as? Object
            if (art?["front"] as? Bool) == false { return nil }
            let group = row["release-group"] as? Object
            let flags = group?["secondary-types"] as? [String] ?? []
            // A studio track can be bundled with a concert under the
            // very same ISRC. Never rank that above the actual release.
            if studio && (flags.contains("Live") || marked(album, live)) { return nil }
            let date = String(((row["date"] as? String) ?? "").prefix(4))
            let year = marked(date, #"^[0-9]{4}$"#) ? date : ""
            var priority = score
            if (art?["front"] as? Bool) == true { priority += 8 }
            if flags.contains("Compilation") { priority -= 5 }
            if LyricHit.key(album) == LyricHit.key(title) { priority += 3 }
            if !year.isEmpty { priority += 1 }
            let item = TideCoverCandidate(id: id, artist: artist, title: title, album: album, year: year)
            return Edition(candidate: item, priority: priority)
        }
    }

    private static func matching(_ rows: [Object], query: TrackQuery, title: String, isrc: String?) -> [Recording] {
        let expected = LyricHit.key(title)
        let credits = query.terms.credits
        return rows.prefix(12).compactMap { row -> Recording? in
            guard let id = row["id"] as? String, TideCoverEndpoint.mbid(id),
                  let name = clean(row["title"]), row["video"] as? Bool != true,
                  let length = row["length"] as? Double, TrackQuery.compatible(length / 1000, query.duration),
                  let people = row["artist-credit"] as? [Object], (1...24).contains(people.count) else { return nil }
            let names = people.compactMap { clean($0["name"]) }
            guard names.count == people.count else { return nil }
            let byline = names.joined(separator: " & ")
            guard byline.utf8.count <= 512 else { return nil }
            let info = TideSongTags(name, byline)
            guard !info.credits.isEmpty, info.song == expected,
                  query.artist.isEmpty || info.credits.first == credits.first,
                  credits.allSatisfy(info.credits.contains) else { return nil }
            if let isrc, (row["isrcs"] as? [String])?.contains(isrc) != true { return nil }
            if let note = clean(row["disambiguation"]), marked(note), !marked(title) { return nil }
            let score = (credits == info.credits ? 8 : 0) + (abs(length / 1000 - query.duration) <= 1 ? 2 : 0)
            let releases = editions(row["releases"] as? [Object] ?? [], artist: byline, title: name, score: score)
            return Recording(id: id, artist: byline, title: name, priority: score, editions: releases)
        }
    }

    private func rows(_ endpoint: TideCoverEndpoint, key: String) async throws -> [Object] {
        let data = try await http.read(endpoint)
        guard let item = try JSONSerialization.jsonObject(with: data) as? Object, let rows = item[key] as? [Object] else {
            throw LookupFailure.invalid
        }
        try Task.checkCancellation()
        return rows
    }

    func search(_ query: TrackQuery, isrc: String? = nil, automatic: Bool = false) async throws -> [TideCoverCandidate] {
        let tags = query.terms
        var title = tags.title
        // Explicitly labelled game/video titles sometimes have a second
        // song name after a dash. Preserve any recording version on it.
        if let split = title.range(of: " song - ", options: .caseInsensitive),
           title[..<split.lowerBound].split(separator: " ").count >= 3,
           !Self.marked(String(title[..<split.lowerBound])) {
            title = String(title[split.upperBound...])
        }
        guard !TideSearchHints.isMissingTitle(title),
              !tags.artists.contains(where: TideSearchHints.isMissingArtist) else { throw LookupFailure.invalid }
        func quoted(_ field: String) throws -> String {
            guard !Self.marked(field, #"[\\@#%]|://|\d{7,}|\.(?:mp3|m4a|flac|ogg|mp4|wav|aac|opus)$"#) else {
                throw LookupFailure.invalid
            }
            return "\"" + field.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var expression = try "recording:" + quoted(title)
        if !query.artist.isEmpty, let lead = tags.artists.first {
            expression += try " AND artist:" + quoted(lead)
        }
        var recordings = [Recording]()
        if let isrc, isrc.utf8.count == 12,
           isrc.range(of: #"^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$"#, options: .regularExpression) != nil {
            let hits = try await rows(.search("isrc:" + isrc), key: "recordings")
            recordings = Self.matching(hits, query: query, title: title, isrc: isrc)
        }
        if automatic, isrc != nil, recordings.isEmpty { return [] }
        if recordings.flatMap(\.editions).isEmpty, !automatic || isrc == nil {
            let hits = try await rows(.search(expression), key: "recordings")
            recordings = Self.matching(hits, query: query, title: title, isrc: nil)
        }
        if automatic {
            guard recordings.count == 1 else { return [] }
        }
        var choices = recordings.flatMap(\.editions)
        // The text index omits artwork availability. For larger sets, ask
        // once about the best recording instead of probing dozens of URLs.
        if choices.count > 6, let best = recordings.max(by: { $0.priority < $1.priority }) {
            do {
                let releases = try await rows(.releases(best.id), key: "releases")
                let verified = Self.editions(releases, artist: best.artist, title: best.title, score: best.priority)
                let known = Set(releases.compactMap { $0["id"] as? String })
                choices.removeAll { known.contains($0.candidate.id) }
                choices += verified
            } catch {
                // A failed enrichment never discards valid index results.
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        choices.sort { $0.priority > $1.priority }
        var results = [TideCoverCandidate]()
        var counts = [String: Int]()
        for row in choices {
            let item = row.candidate
            let album = LyricHit.key(item.album)
            guard counts[album, default: 0] < 2, !results.contains(where: { $0.id == item.id }) else { continue }
            counts[album, default: 0] += 1
            results.append(item)
            if results.count == 6 { break }
        }
        return results
    }

    func image(_ candidate: TideCoverCandidate, large: Bool) async throws -> Data {
        let data = try await http.read(.front(candidate.id, large: large))
        // ImageIO still has to validate the header and pixel budget in UI.
        guard data.starts(with: [0xff, 0xd8, 0xff]) else { throw LookupFailure.invalid }
        return data
    }
}
