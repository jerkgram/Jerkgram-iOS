import Foundation
#if canImport(TelegramCore)
import TelegramCore
#endif

// Local hints have no persistent representation. Metadata can suggest a
// candidate. It cannot change the identity or authorization of a document.
struct TideSearchHints: Equatable {
    var filename: String?
    var title: String?
    var artist: String?
    var documentArtist: String?
    var documentTitle: String?
    var isrc: String?

    init(filename: String? = nil, title: String? = nil, artist: String? = nil,
         documentArtist: String? = nil, documentTitle: String? = nil, isrc: String? = nil) {
        self.filename = filename
        self.title = title
        self.artist = artist
        self.documentArtist = documentArtist
        self.documentTitle = documentTitle
        self.isrc = TideEmbeddedTags.canonicalISRC(isrc)
    }

    static func isMissingArtist(_ value: String?) -> Bool {
        JerkgramMusicMetadata.isMissingArtist(value)
    }

    static func isMissingTitle(_ value: String?) -> Bool {
        JerkgramMusicMetadata.isMissingTitle(value)
    }

    static func descriptor(_ value: String?, artist: Bool) -> String? {
        JerkgramMusicMetadata.descriptor(value, artist: artist)
    }

    static func stem(_ filename: String?) -> String? {
        JerkgramMusicMetadata.filenameStem(filename)
    }

    private static func split(_ name: String) -> (title: String, artist: String, credits: [String])? {
        guard name.utf8.count <= 240, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let clean = name.precomposedStringWithCompatibilityMapping
        guard let sep = clean.range(of: #"\s+[-‐‑−]\s+|\s*[—–]\s*"#, options: .regularExpression) else { return nil }
        let artist = clean[..<sep.lowerBound].trimmingCharacters(in: .whitespaces)
        let song = clean[sep.upperBound...].trimmingCharacters(in: .whitespaces)
        guard artist.contains(where: \.isLetter) else { return nil }
        // Keep both fields visible to the caller even when the song is
        // itself a placeholder. Falling through would leak the raw pair.
        let credits = TideSongTags("", artist).artists
        if !credits.contains(where: isMissingArtist) {
            // A series title can look like a performer. Preserve both
            // halves so the suffix remains an alternate title, not a lead.
            if TrackQuery.seriesTitle(TideSongTags(artist, "").title) { return nil }
            // "Song - Sunshine Remix" is ambiguous. Keep the whole name.
            guard song.range(of: #"^(?:[\[(]\s*)?"# + TideSongTags.version + #"(?:\s+(?:(?:at|from|in|on|version|mix|edit)\b.*|\d{4})|[\])\s]*)$"#,
                             options: [.regularExpression, .caseInsensitive]) == nil,
                  song.range(of: #"\s+(?:remix|rework|edit|mix|dub|version|bootleg|ремикс|версия)$"#,
                             options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        }
        return (song, artist, credits)
    }

    static func splitQuery(_ name: String, duration: Double) -> TrackQuery? {
        guard let pair = split(name), !isMissingArtist(pair.credits.first),
              let query = media(pair.title, pair.artist, duration, manual: false), !query.artist.isEmpty else { return nil }
        return query
    }

    static func media(_ rawTitle: String?, _ rawArtist: String?, _ duration: Double, manual: Bool) -> TrackQuery? {
        guard var title = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              title.utf8.count <= 240, !isMissingTitle(title) else { return nil }
        if JerkgramMusicMetadata.hasAudioExtension(title) {
            guard let safe = stem(title), manual || split(safe) != nil else { return nil }
            title = safe
        }
        guard let cleanTitle = descriptor(title, artist: false) else { return nil }
        title = cleanTitle
        var artist = descriptor(rawArtist, artist: true)
        if manual, artist == nil, !isMissingArtist(rawArtist) { return nil }
        let missing = artist == nil
        if let pair = split(title) {
            guard !isMissingTitle(pair.title) else { return nil }
            if pair.credits.contains(where: isMissingArtist) {
                // In title-only searches the prefix is still part of the raw
                // request. Sanitize its individual credits before any lookup.
                let known = pair.credits.filter { !isMissingArtist($0) }.joined(separator: " & ")
                title = pair.title
                if !known.isEmpty {
                    if isMissingArtist(pair.credits.first) {
                        title += " (feat. " + known + ")"
                    } else if missing && manual {
                        artist = known
                    } else {
                        title = known + " - " + title
                    }
                }
            } else if missing && manual {
                title = pair.title
                artist = pair.artist
            }
        }
        guard let raw = TrackQuery(title, artist, duration, titleOnly: artist == nil) else { return nil }
        // Never promote a guest to primary when the lead is a placeholder.
        let credits = raw.terms.artists
        guard credits.contains(where: isMissingArtist) else { return raw }
        let cleaned = credits.filter { !isMissingArtist($0) }
        if raw.artist.isEmpty || isMissingArtist(credits.first) {
            let suffix = cleaned.isEmpty ? "" : " (feat. " + cleaned.joined(separator: " & ") + ")"
            return TrackQuery(raw.terms.title + suffix, nil, duration, titleOnly: true)
        }
        return TrackQuery(raw.terms.title, cleaned.joined(separator: " & "), duration)
    }

    func queries(duration: Double, lead: String? = nil, fallbackTitle: String? = nil) -> [TrackQuery] {
        var result: [TrackQuery] = []
        let taggedArtist = Self.isMissingArtist(artist) ? nil : artist
        let taggedTitle = Self.isMissingTitle(title) ? nil : title
        let originalArtist = Self.isMissingArtist(documentArtist) ? nil : documentArtist
        let main = lead ?? originalArtist.flatMap { TideSongTags("", $0).artists.first }
        func add(_ candidate: TrackQuery?) {
            guard let candidate, main == nil || candidate.terms.credits.first == main.map(LyricHit.key),
                  !result.contains(candidate) else { return }
            result.append(candidate)
        }
        if taggedTitle != nil || taggedArtist != nil {
            add(TrackQuery.media(taggedTitle ?? fallbackTitle, taggedArtist ?? originalArtist ?? lead, duration))
        }
        if let stem = Self.stem(filename), let pair = Self.split(stem) {
            add(TrackQuery.media(pair.title, pair.artist, duration))
        }
        return result
    }

    func manualProposal(duration: Double) -> TrackQuery? {
        guard let name = Self.stem(documentTitle) ?? Self.stem(filename) else { return nil }
        return Self.media(name, documentArtist, duration, manual: true)
    }

    // Local byline only. Never infer a singer from a lyrics provider, a
    // single dash in a title, an unstructured filename or a chat sender.
    func recoveredArtist(for rawTitle: String?, artist rawArtist: String?) -> String? {
        guard Self.isMissingArtist(rawArtist) else { return nil }
        return resolve(title: rawTitle, artist: rawArtist).artist
    }
}

// One allowance for the original lookup, every fallback including late
// metadata, and the optional TTML verification. Shared transport pacing
// and per-provider Retry-After apply independently.
actor TideLookupQuota {
    private var remaining = 12

    func take() throws {
        guard remaining > 0 else { throw LookupFailure.missing }
        remaining -= 1
    }
}

extension TrackQuery {
    static func media(_ title: String?, _ artist: String?, _ duration: Double) -> TrackQuery? {
        TideSearchHints.media(title, artist, duration, manual: false)
    }

    func sameLocalTitle(_ other: TrackQuery) -> Bool {
        guard !terms.song.isEmpty else { return false }
        if terms.song == other.terms.song { return true }
        return truncated && (terms.song.count >= 5 || (terms.song.count >= 3 && !artist.isEmpty && terms.credits == other.terms.credits))
            && other.terms.song.hasPrefix(terms.song)
            && other.terms.title.range(of: TideSongTags.version, options: [.regularExpression, .caseInsensitive]) == nil
    }

    // Only the original document may authorize an automatic match.
    // These credits improve ranking in the confirmation list.
    func discoveryPair(_ hints: TideSearchHints) -> TrackQuery? {
        guard artist.isEmpty else { return nil }
        if let local = hints.queries(duration: duration, fallbackTitle: title)
            .first(where: { !$0.artist.isEmpty && sameLocalTitle($0) }) { return local }
        return TideSearchHints.splitQuery(title, duration: duration)
    }

    var incompleteTitle: Bool {
        truncated || artist.isEmpty
    }

    // Treat additional titles as discovery evidence only. A matching duration
    // and a plausible alternate title cannot override the original credits.
    func alternatives(_ hints: TideSearchHints, pair: TrackQuery?) -> [(request: TrackQuery, expected: TrackQuery)] {
        let lead = artist.isEmpty ? nil : terms.artists.first
        var results: [(request: TrackQuery, expected: TrackQuery)] = []
        let used = Set(variants.map(\.keywords))
        func add(_ candidate: TrackQuery?, expected: TrackQuery? = nil) {
            guard let candidate, !candidate.terms.song.isEmpty,
                  candidate.terms.song.count >= 3 || (!candidate.artist.isEmpty && candidate == pair),
                  !used.contains(candidate.keywords),
                  !results.contains(where: { $0.request.keywords == candidate.keywords }),
                  (pair ?? self).terms.preservesVersion((expected ?? candidate).terms) else { return }
            results.append((candidate, expected ?? candidate))
        }
        func addTitle(_ raw: String) {
            let value = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".…-—–")))
            guard value.range(of: #"^(?:feat(?:uring)?|ft|фт|при\s+уч(?:астии)?)(?:\.|\s)"#,
                              options: [.regularExpression, .caseInsensitive]) == nil else { return }
            add(TrackQuery.media(value, lead, duration))
        }
        if let pair {
            add(pair)
            for request in pair.variants.dropFirst() { add(request, expected: pair) }
            // If all named searches miss, a title may still yield an
            // indexed transliteration. This cannot become an auto-match.
            add(TrackQuery.media(pair.terms.title, nil, duration))
        }
        let title = terms.title
        if title.range(of: TideSongTags.version, options: [.regularExpression, .caseInsensitive]) == nil {
            let normalized = title.replacingOccurrences(of: #"\s+(?:-|/|[|:])\s+|:\s+"#, with: " - ", options: .regularExpression)
            let parts = normalized.components(separatedBy: " - ")
            if parts.count > 1 {
                addTitle(parts.last!)
            } else if title.hasSuffix("…") || title.hasSuffix("...") {
                addTitle(title)
            }
            if let range = title.range(of: #"[\(\[][^()\[\]]+[\)\]]"#, options: .regularExpression) {
                let body = String(title[range].dropFirst().dropLast())
                if body.contains(where: \.isLetter), LyricHit.key(body).count >= 4 {
                    addTitle(body)
                }
                addTitle(title.replacingCharacters(in: range, with: " "))
            }
            if pair == nil && parts.count > 1 && albumVariant == nil { addTitle(parts[0]) }
        }
        for item in hints.queries(duration: duration, lead: lead, fallbackTitle: title) { add(item) }
        return results
    }
}

extension LyricHit {
    // Require title evidence at the provider (or the explicit album query)
    // and a compatible clock. An unknown performer is always picker-only.
    func supports(_ variant: TrackQuery, original: TrackQuery, pair: TrackQuery? = nil, album: Bool = false) -> Bool {
        guard TrackQuery.compatible(duration, original.duration),
              alternateDuration.map({ TrackQuery.compatible($0, original.duration) }) ?? true else { return false }
        let tags = TideSongTags(title, artist)
        if !variant.artist.isEmpty && tags.credits.first != variant.terms.credits.first { return false }
        let expected = variant.terms.song
        guard !expected.isEmpty, !tags.song.isEmpty else { return false }
        guard tags.preservesVersion((pair ?? original).terms) else { return false }
        if album { return !variant.artist.isEmpty }
        if tags.song == expected { return true }
        guard expected.count >= 5, tags.song.hasPrefix(expected) else { return false }
        // "Toxic" must not admit "Toxicity" solely because both tracks
        // have similar durations. Explicit ellipses can end mid-word.
        if original.artist.isEmpty && !original.title.hasSuffix("…") && !original.title.hasSuffix("...") {
            let words = tags.title.split(whereSeparator: \.isWhitespace).map { Self.key(String($0)) }
            var prefix = ""
            for word in words {
                prefix += word
                if prefix == expected { return true }
                if prefix.count > expected.count { return false }
            }
            return false
        }
        return true
    }
}
