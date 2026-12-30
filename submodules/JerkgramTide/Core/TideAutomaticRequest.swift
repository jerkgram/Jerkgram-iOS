import Foundation

/// A cover search never consumes the lyric cache, a chat name or a sender.
/// Only typed music metadata is eligible. A missing lead requires a direct
/// recording lookup. Manual search remains available for ambiguous names.
struct TideAutomaticRequest {
    let query: TrackQuery
    let code: String?

    private static func matchesTitle(_ source: TideSongTags, _ other: TideSongTags) -> Bool {
        if source.song == other.song { return true }
        guard TrackQuery.seriesTitle(source.title),
              let separator = source.title.range(of: " - ", options: .backwards),
              source.preservesVersion(other) else { return false }
        return LyricHit.key(String(source.title[separator.upperBound...])) == other.song
    }

    init?(title: String, artist: String, hints: TideSearchHints, duration: Double) {
        let fields = hints.resolve(title: title, artist: artist, duration: duration)
        let code = TideEmbeddedTags.canonicalISRC(hints.isrc)
        var source = fields.catalog
        if fields.conflict {
            // Keep the existing album/series suffix exception narrow.
            guard let local = TrackQuery.media(hints.title, hints.artist, duration),
                  let document = TrackQuery.media(title, artist, duration),
                  local.terms.song != document.terms.song,
                  Self.matchesTitle(document.terms, local.terms) || Self.matchesTitle(local.terms, document.terms),
                  document.artist.isEmpty || local.artist.isEmpty ||
                    document.terms.credits.first == local.terms.credits.first else { return nil }
            source = document
        }
        guard let source, code != nil || !source.artist.isEmpty,
              !source.incompleteTitle || code != nil,
              !source.terms.song.isEmpty,
              [source.title, source.artist].allSatisfy({ field in
                  field.precomposedStringWithCompatibilityMapping.range(
                    of: #"[\\/#@%?=]|\d{7,}|(?:^|\s)(?:www|t)\.|\.(?:mp3|m4a|flac|ogg|mp4|wav|aac|opus)$"#,
                    options: [.regularExpression, .caseInsensitive]) == nil
              }) else { return nil }
        self.query = source
        self.code = code
    }

    /// Reject mismatched editions even under a perfect ISRC. A studio
    /// recording can, for example, be indexed under a live compilation.
    func accepts(_ item: TideCoverCandidate) -> Bool {
        let actual = TideSongTags(item.title, item.artist)
        let expected = query.terms
        if item.fromRed, let code, item.id != code { return false }
        guard !actual.credits.isEmpty, expected.preservesVersion(actual) else { return false }
        if code == nil {
            guard !query.artist.isEmpty, Self.matchesTitle(expected, actual),
                  actual.credits == expected.credits else { return false }
        } else {
            // Even a syntactically valid local code can belong to a different
            // recording. A disagreement cannot authorize a silent replacement.
            guard query.artist.isEmpty || expected.credits.first == actual.credits.first,
                  Self.matchesTitle(expected, actual) || (query.truncated && expected.song.count >= 5 &&
                    actual.song.hasPrefix(expected.song)) else { return false }
        }
        let flags = #"\b(?:live|концерт|концертная|remix|ремикс|karaoke|cover|acoustic|slowed|sped[ -]?up|instrumental)\b"#
        if item.album.range(of: flags, options: [.caseInsensitive, .regularExpression]) != nil,
           LyricHit.key(item.album) != actual.song { return false }
        return true
    }

    /// One RED candidate or one official edition, never a gallery download.
    /// If there is a known ISRC, a failed ID match cannot silently become
    /// a match on just the text fields.
    func candidate(red: Bool, archive: TideCoverCatalog = TideCoverCatalog(),
                   catalog: TideRedCovers = TideRedCovers()) async throws -> TideCoverCandidate? {
        try Task.checkCancellation()
        if red {
            let hits = try await catalog.search(query, code: code)
            guard hits.count == 1, let hit = hits.first, accepts(hit) else { return nil }
            return hit
        }
        let editions = try await archive.search(query, isrc: code, automatic: true)
        return editions.first(where: accepts)
    }
}

/// Compare proportional, center-cropped sRGB samples. An upgrade must have
/// more real pixels and preserve the artwork, even when the song matches.
enum TideCoverQuality {
    static let grid = 16
    static func improves(_ edge: Int, over current: Int) -> Bool {
        edge >= 384 && current >= 0 && Double(edge) >= Double(current) * 1.25
    }

    static func detail(_ pixels: [UInt8]) -> Double {
        // Mean luma Laplacian energy at the same sample scale. Discard
        // small compression residuals, limit isolated edge outliers.
        let side = 384
        guard pixels.count == side * side * 4 else { return 0 }
        var previous = [Int](repeating: 0, count: side * 3)
        var total = 0
        for y in 0..<side {
            let row = y % 3 * side
            for x in 0..<side {
                let i = (side * y + x) * 4
                previous[row + x] = (Int(pixels[i]) * 3 + Int(pixels[i + 1]) * 6 + Int(pixels[i + 2])) / 10
            }
            guard y > 1 else { continue }
            let mid = (y - 1) % 3 * side, top = (y - 2) % 3 * side
            for x in 1..<(side - 1) {
                let p = mid + x
                let h = previous[p - 1] + previous[p + 1]
                let v = previous[top + x] + previous[row + x]
                let laplace = max(0, min(160, abs(previous[p] * 4 - h - v)) - 8)
                total += laplace * laplace
            }
        }
        return Double(total) / Double((side - 2) * (side - 2))
    }

    static func sameEdition(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let n = grid * grid
        guard a.count == n * 4, a.count == b.count else { return false }
        var error = 0, outliers = 0
        for offset in stride(from: 0, to: a.count, by: 4) {
            var delta = 0
            for channel in 0..<3 { delta += abs(Int(a[offset + channel]) - Int(b[offset + channel])) }
            error += delta
            if delta > 120 { outliers += 1 }
        }
        return error <= n * 3 * 14 && outliers <= n / 10
    }
}
