import Foundation

// Derived search data only. TrackQuery retains the original tags for the
// player, picker, duration checks and restoration, even on a shorter retry.
struct TideSongTags: Equatable {
    let title: String
    let artists: [String]
    let inferredGuests: Bool
    var song: String { LyricHit.key(title) }
    var credits: [String] { artists.map(LyricHit.key) }

    // Hints may restore a title, never replace an explicitly labelled
    // recording with a studio take or another version of the same song.
    func preservesVersion(_ other: TideSongTags) -> Bool {
        if song == other.song { return true }
        return title.range(of: Self.version, options: [.regularExpression, .caseInsensitive]) == nil
            && other.title.range(of: Self.version, options: [.regularExpression, .caseInsensitive]) == nil
    }

    private static let feature = #"(?:feat(?:uring)?|ft|фт|при\s+уч(?:астии)?)(?:\.\s*|\s+)"#
    private static let promotion = #"(?:official (?:music )?(?:video|audio)|lyrics?|lyric video)"#
    static let version = #"\b(?:remix|mix|live|slowed|reverb|acoustic|sped[ -]?up|speed[ -]?up|radio edit|edit|version|cover|instrumental|remaster(?:ed)?|extended|deluxe|original|karaoke|demo|unplugged|session|bootleg|nightcore|dub|vip|mixed|rework|remake|mono|stereo|reprise|clean|explicit|club mix|sped|премьера|ремикс|кавер|версия)\b"#
    private static let bracket = #"(\([^()]*\)|\[[^\[\]]*\])"#

    private static func clean(_ input: String) -> String {
        input.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"[‘’ʼ]"#, with: "'", options: .regularExpression)
            .replacingOccurrences(of: #"\s*[—–]\s*|\s+[‐‑−]\s+"#, with: " - ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func names(_ input: String) -> [String] {
        let separated = input.replacingOccurrences(
            of: #"\s*(?:,|&|×)\s*|\s+(?:x|х|/)\s+|\s+"# + feature,
            with: "\n", options: [.regularExpression, .caseInsensitive])
        return separated.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    init(_ title: String, _ artist: String) {
        var guests: [String] = []
        var inferred = false
        var artistVersion = ""
        func extract(_ string: String, artistField: Bool, known: [String] = []) -> String {
            var result = Self.clean(string)
            // Examine complete groups only. A producer, remix, edition, etc.
            // in unrecognized parentheses stays part of the recording name.
            var start = result.startIndex
            while let group = result.range(of: Self.bracket, options: .regularExpression, range: start..<result.endIndex) {
                let body = result[group].dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                if let marker = body.range(of: "^" + Self.feature, options: [.regularExpression, .caseInsensitive]) {
                    guests += Self.names(String(body[marker.upperBound...]))
                } else if body.range(of: "^" + Self.promotion + "$", options: [.regularExpression, .caseInsensitive]) == nil {
                    // Bare brackets are tentative even if they look like
                    // credits. A single title annotation needs corroboration
                    // in the artist tag. Keep unknown edition labels intact.
                    let names = Self.names(body)
                    let corroborated = names.allSatisfy { known.contains(LyricHit.key($0)) }
                    guard group.lowerBound > result.startIndex, !names.isEmpty,
                          artistField || names.count > 1 || corroborated,
                          names.allSatisfy({ $0.contains(where: \.isLetter) }),
                          body.range(of: Self.version, options: [.regularExpression, .caseInsensitive]) == nil else {
                        start = group.upperBound
                        continue
                    }
                    inferred = true
                    guests += names
                }
                result.replaceSubrange(group, with: " ")
                start = result.startIndex
            }
            result = Self.clean(result)
            if let marker = result.range(of: #"\s+"# + Self.feature, options: [.regularExpression, .caseInsensitive]) {
                let tail = result[marker.upperBound...]
                let boundary = #" - | \(| \[|\s+"# + Self.version
                let end = tail.range(of: boundary, options: [.regularExpression, .caseInsensitive])?.lowerBound ?? tail.endIndex
                guests += Self.names(String(tail[..<end]))
                if artistField, end < tail.endIndex {
                    artistVersion = String(tail[end...])
                    result.removeSubrange(marker.lowerBound...)
                } else {
                    result.removeSubrange(marker.lowerBound..<end)
                }
            }
            return Self.clean(result)
        }

        let main = Self.names(extract(artist, artistField: true))
        let known = (main.dropFirst() + guests).map(LyricHit.key)
        var song = extract(title, artistField: false, known: known)
        if let divider = song.range(of: " - ") {
            let prefix = Self.names(String(song[..<divider.lowerBound])).map(LyricHit.key)
            if prefix == main.map(LyricHit.key) || prefix == main.prefix(1).map(LyricHit.key) {
                song = String(song[divider.upperBound...])
            }
        }
        let withoutLabel = song.replacingOccurrences(of: #"(?: - | )"# + Self.promotion + "$",
                                                      with: "", options: [.regularExpression, .caseInsensitive])
        self.title = (withoutLabel.isEmpty ? song : withoutLabel) + artistVersion
        self.inferredGuests = inferred
        var seen = Set<String>()
        self.artists = (main + guests).filter { seen.insert(LyricHit.key($0)).inserted }
    }
}

extension TrackQuery {
    // A user can submit one explicit "Artist — Track" in the search sheet.
    // Missing credits allow discovery only. A choice must be confirmed.
    static func manual(_ title: String?, _ artist: String?, _ duration: Double) -> TrackQuery? {
        TideSearchHints.media(title, artist, duration, manual: true)
    }

    var keywords: String { artist.isEmpty ? title : title + " " + artist }

    // LRC.RED can split an apostrophe into two tokens even when its own
    // canonical title contains one. Try the joined spelling only as a RED
    // retrieval key. All matches still use the original fields. A series
    // title already has the more specific suffix/album route.
    var joinedApostrophe: TrackQuery? {
        let lead = artist.isEmpty ? "" : (terms.artists.first ?? artist)
        guard (terms.title.contains("'") || lead.contains("'")), albumVariant == nil else { return nil }
        let name = terms.title.replacingOccurrences(of: "'", with: "")
        let credit = lead.replacingOccurrences(of: "'", with: "")
        guard artist.isEmpty || !credit.isEmpty else { return nil }
        return TrackQuery(name, artist.isEmpty ? nil : credit, duration, titleOnly: artist.isEmpty)
    }

    // At most three rounds. Each provider sees the submitted fields before
    // normalized terms and the lead artist alone. No file or duration is sent.
    var variants: [TrackQuery] {
        var result = [self]
        if artist.isEmpty {
            if let normalized = TrackQuery.media(terms.title, nil, duration), normalized != self {
                result.append(normalized)
            }
            return result
        }
        let name = terms.title.replacingOccurrences(of: #"[^\p{L}\p{M}\p{N}'+]+"#, with: " ", options: .regularExpression)
        for credits in [terms.artists, Array(terms.artists.prefix(1))] {
            if let next = TrackQuery(name, credits.joined(separator: " "), duration),
               !result.contains(where: { $0.keywords == next.keywords }) {
                result.append(next)
            }
        }
        return result
    }

    // One unlabeled name in the title may equally be an edition. Preserve
    // it for all automatic comparisons. A final manual query by the lead can
    // only return a track whose credits independently name this exact guest.
    var possibleGuest: (request: TrackQuery, expected: TrackQuery)? {
        let name = terms.title
        guard terms.artists.count == 1, let lead = terms.artists.first,
              let range = name.range(of: #" (?:\([^()\[\]]+\)|\[[^()\[\]]+\])$"#, options: .regularExpression) else { return nil }
        let guest = name[range].dropFirst(2).dropLast().trimmingCharacters(in: .whitespaces)
        let song = String(name[..<range.lowerBound])
        guard guest.contains(where: \.isLetter),
              guest.range(of: TideSongTags.version, options: [.regularExpression, .caseInsensitive]) == nil,
              let request = TrackQuery(song, lead, duration),
              let expected = TrackQuery(song, lead + " feat. " + guest, duration),
              expected.terms.credits == [LyricHit.key(lead), LyricHit.key(guest)] else { return nil }
        return (request, expected)
    }

    // Keyword search also checks album names at LRCLIB. An album match
    // alone can only be offered in the picker with explicit confirmation.
    static func seriesTitle(_ name: String) -> Bool {
        guard let suffix = name.range(of: #" song(?:$| - )"#, options: [.regularExpression, .caseInsensitive]),
              name[..<suffix.lowerBound].split(separator: " ").count >= 3 else { return false }
        return name[suffix.upperBound...].range(of: TideSongTags.version, options: [.regularExpression, .caseInsensitive]) == nil
    }

    var albumVariant: TrackQuery? {
        let name = terms.title
        guard !artist.isEmpty, Self.seriesTitle(name),
              let suffix = name.range(of: #" song(?:$| - )"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return TrackQuery(String(name[..<suffix.lowerBound]), terms.artists.first, duration)
    }
}
