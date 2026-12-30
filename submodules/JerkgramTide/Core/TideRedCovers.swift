import Foundation

/// Artwork catalog gated by the picker or separate per-account consent.
/// This client has no ability to fetch lyrics or to set a lyric preference.
struct TideRedCovers {
    let http: LyricHTTP
    init(http: LyricHTTP = .shared) { self.http = http }

    private struct Row: Decodable {
        let title: String
        let artist: String
        let album: String?
        let duration: Double
        let cover: String
        let isrc: String
    }
    private struct Item: Decodable {
        let row: Row?
        init(from decoder: Decoder) throws { row = try? Row(from: decoder) }
    }
    private struct Page: Decodable { let hits: [Item] }

    func search(_ query: TrackQuery, code: String?) async throws -> [TideCoverCandidate] {
        let decoder = JSONDecoder()
        let rows: [Row]
        if let code {
            let data = try await http.recording(code, authorize: nil)
            rows = [try decoder.decode(Row.self, from: data)]
        } else {
            let request = query.joinedApostrophe ?? query
            let data = try await http.get(.red, request)
            rows = try decoder.decode(Page.self, from: data).hits.prefix(30).compactMap(\.row)
        }
        try Task.checkCancellation()
        var choices = [TideCoverCandidate]()
        for row in rows {
            guard row.isrc.count == 12, TideEmbeddedTags.canonicalISRC(row.isrc) == row.isrc,
                  code == nil || row.isrc == code,
                  row.cover == "https://lrc.red/s/\(row.isrc).webp",
                  TrackQuery.compatible(row.duration, query.duration),
                  let actual = TrackQuery(row.title, row.artist, row.duration),
                  !choices.contains(where: { $0.id == row.isrc }) else { continue }
            if code != nil {
                let hit = LyricHit(source: .red, title: row.title, artist: row.artist,
                                   duration: row.duration, isrc: row.isrc, record: nil)
                do {
                    try LyricSearch.validateRecording(hit, actual: actual, duration: query.duration,
                                                      query: query, artist: query.artist, original: query)
                } catch { continue }
            } else {
                guard actual.terms.song == query.terms.song,
                      query.artist.isEmpty || actual.terms.credits.first == query.terms.credits.first else { continue }
            }
            guard query.terms.credits.dropFirst().allSatisfy(actual.terms.credits.contains) else { continue }
            let name = row.album ?? ""
            let album = name.isEmpty || name.utf8.count > 240 || name.rangeOfCharacter(from: .controlCharacters) != nil
                ? row.title : name
            // Show the actual album, including compilation or Live. The same
            // recording can be attached to a completely different sleeve.
            choices.append(TideCoverCandidate(id: row.isrc, artist: row.artist, title: row.title, album: album, year: "LRC.RED"))
            if choices.count == 4 { break }
        }
        return choices
    }
}

extension TideCoverCandidate {
    var fromRed: Bool { TideEmbeddedTags.canonicalISRC(id) == id }

    func fetch(_ catalog: TideCoverCatalog, large: Bool) async throws -> Data {
        if fromRed { return try await LyricHTTP.shared.cover(id) }
        return try await catalog.image(self, large: large)
    }
}
