import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LyricProvider: String, Codable {
    case red = "LRC.RED"
    case lib = "LRCLIB"

    var host: String { self == .red ? "lrc.red" : "lrclib.net" }
    var credit: URL { URL(string: "https://\(host)/")! }

    static let agent = "Jerkgram/2.0.0 (https://jerkgram.github.io/; jerkgram@gmail.com)"

    func request(_ query: TrackQuery, isrc: String? = nil) throws -> URLRequest {
        try makeRequest(query, isrc: isrc, metadata: false)
    }

    // One explicitly requested, identifier-only metadata lookup. Passing
    // an ISRC as a search keyword is not a recording lookup on LRC.RED.
    func recording(_ code: String) throws -> URLRequest {
        try makeRequest(nil, isrc: code, metadata: true)
    }

    private func makeRequest(_ query: TrackQuery?, isrc: String?, metadata: Bool) throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "https"
        url.host = host
        if let isrc {
            guard self == .red, isrc.range(of: "^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$", options: .regularExpression) != nil,
                  isrc.utf8.count == 12 else { throw LookupFailure.invalid }
            url.path = metadata ? "/s/\(isrc).json" : "/s/\(isrc).ttml"
        } else {
            guard let query, !query.terms.artists.contains(where: TideSearchHints.isMissingArtist) else {
                throw LookupFailure.invalid
            }
            url.path = self == .red ? "/search.json" : "/api/search"
            url.queryItems = [URLQueryItem(name: "q", value: query.keywords)]
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let address = url.url else { throw LookupFailure.invalid }
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(isrc == nil || metadata ? "application/json" : "application/ttml+xml", forHTTPHeaderField: "Accept")
        request.setValue(Self.agent, forHTTPHeaderField: "User-Agent")
        return request
    }
}

// One flight across all visible hosts. Cooldown belongs to a service, not a song.
actor LyricHTTP {
    static let shared = LyricHTTP()
    typealias Authorization = @Sendable () async throws -> Void
    typealias Transfer = (URLRequest) async throws -> Data
    private let transfer: Transfer
    private var busy = false
    private var ready = Date.distantPast
    private var blocked: [LyricProvider: Date] = [:]

    init(transfer: @escaping Transfer = LyricsRequest.fetch) { self.transfer = transfer }

    func get(_ provider: LyricProvider, _ query: TrackQuery, isrc: String? = nil, authorize: Authorization? = nil) async throws -> Data {
        try await run(provider, request: provider.request(query, isrc: isrc), authorize: authorize)
    }

    func recording(_ code: String, authorize: Authorization?) async throws -> Data {
        try await run(.red, request: LyricProvider.red.recording(code), authorize: authorize)
    }

    // Both approved artwork paths use the same host limits
    // and ephemeral, non-redirecting transfer as the other LRC.RED calls.
    func cover(_ code: String) async throws -> Data {
        guard TideEmbeddedTags.canonicalISRC(code) == code, code.utf8.count == 12,
              let url = URL(string: "https://lrc.red/s/\(code).webp") else { throw LookupFailure.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(LyricProvider.agent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/webp", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let data = try await run(.red, request: request, authorize: nil)
        guard TideCoverStore.redImage(data) else { throw LookupFailure.invalid }
        return data
    }

    private func run(_ provider: LyricProvider, request: URLRequest, authorize: Authorization?) async throws -> Data {
        while busy { try await Task.sleep(nanoseconds: 80_000_000) }
        try Task.checkCancellation()
        if let until = blocked[provider], until > Date() {
            throw LookupFailure.limited(Int(min(Double(Int32.max), ceil(until.timeIntervalSinceNow))))
        }
        busy = true
        defer {
            busy = false
            ready = Date().addingTimeInterval(0.42)
        }
        let wait = min(0.5, ready.timeIntervalSinceNow)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        try Task.checkCancellation()
        if let authorize {
            // Check after queueing and cooldown, at the transport boundary.
            try await authorize()
            try Task.checkCancellation()
        }
        do {
            let data = try await transfer(request)
            try Task.checkCancellation()
            return data
        } catch LookupFailure.limited(let seconds) {
            let delay = Double(max(1, seconds)) * Double.random(in: 1.01...1.15)
            blocked[provider] = Date().addingTimeInterval(delay)
            throw LookupFailure.limited(Int(min(Double(Int32.max), ceil(delay))))
        }
    }
}

struct LyricHit: Codable, Equatable {
    let source: LyricProvider
    let title: String
    let artist: String
    let duration: Double
    let isrc: String?
    let record: LRCLibRecord?

    static func key(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .filter { $0.isLetter || $0.isNumber }
    }

    fileprivate struct Match {
        let lead: Bool
        let duration: Bool
        let title: Bool
        let credits: Bool
        let inferred: Bool

        var complete: Bool { lead && duration && title && credits }

        func offer(expanded: Bool) -> Bool {
            if inferred { return complete }
            return !expanded || (lead && duration)
        }

        // Stable ordering by lead, duration, title, then complete credits.
        var rank: Int {
            (lead ? 8 : 0) + (duration ? 4 : 0) + (title ? 2 : 0) + (credits ? 1 : 0)
        }
    }

    // Catalogs use both "и" and "&" between Russian names. Only compare
    // complete ordered credits, without changing search terms or display tags.
    private static func equivalentCredits(_ lhs: TideSongTags, _ rhs: TideSongTags) -> Bool {
        func parts(_ tags: TideSongTags) -> [String] {
            tags.artists.flatMap { name in
                name.lowercased().components(separatedBy: " и ").map(key)
            }
        }
        let a = parts(lhs), b = parts(rhs)
        guard a.count == b.count, !a.isEmpty, !a.contains(""), !b.contains("") else { return false }
        if a == b { return true }
        // Avoid accepting short stage names or one-word homonyms by sound.
        guard a.count >= 2 else { return false }
        return zip(a, b).allSatisfy { left, right in
            if left == right { return true }
            let (local, latin) = left.utf8.allSatisfy { $0 < 128 } ? (right, left) : (left, right)
            guard local.count >= 3, latin.count >= 3, latin.utf8.allSatisfy({ $0 < 128 }),
                  local.range(of: #"^[а-я0-9]+$"#, options: .regularExpression) != nil else { return false }
            return local.map { roman[$0] ?? String($0) }.joined() == latin
        }
    }

    private static let roman = Dictionary(uniqueKeysWithValues: zip(
        "абвгдежзийклмнопрстуфхцчшщъыьэюя",
        ["a","b","v","g","d","e","zh","z","i","y","k","l","m","n","o","p",
         "r","s","t","u","f","kh","ts","ch","sh","shch","","y","","e","yu","ya"]
    ))

    func conflictingDuration(_ query: TrackQuery) -> Double? {
        if let alternateDuration, !TrackQuery.compatible(alternateDuration, query.duration) { return alternateDuration }
        return TrackQuery.compatible(duration, query.duration) ? nil : duration
    }

    // The alternate duration belongs to the manual word-sync preview.
    // Automatic decoding checks the document independently and can still
    // use a valid line-synced record if that preview is out of range.
    fileprivate func comparison(_ query: TrackQuery, picker: Bool = true) -> Match {
        let tags = TideSongTags(title, artist)
        let actual = tags.credits, expected = query.terms.credits
        let sameTitle = !tags.song.isEmpty && tags.song == query.terms.song
        let sameCredits = !actual.contains("") && (actual == expected ||
            (sameTitle && Self.equivalentCredits(tags, query.terms)))
        return Match(
            lead: !query.artist.isEmpty && actual.first?.isEmpty == false && (actual.first == expected.first || sameCredits),
            duration: picker ? conflictingDuration(query) == nil : TrackQuery.compatible(duration, query.duration),
            title: sameTitle,
            credits: sameCredits,
            inferred: tags.inferredGuests || query.terms.inferredGuests
        )
    }

    func matches(_ query: TrackQuery) -> Bool {
        let match = comparison(query, picker: false)
        return !query.incompleteTitle && match.complete && !match.inferred
    }

    func sameRecord(as other: LyricHit) -> Bool {
        guard source == other.source else { return false }
        if let isrc { return isrc == other.isrc }
        if let id = record?.id { return id == other.record?.id }
        return self == other
    }

    // An optional snapshot for the picker. Disk entries written by 216 have
    // none. Automatic selection and restoration always validate the payload.
    var verifiedQuality: Int? = nil
    var alternateDuration: Double? = nil

    func requiresConfirmation(_ query: TrackQuery) -> Bool {
        let match = comparison(query)
        return query.incompleteTitle || !match.complete || match.inferred
    }

    var preferredQuality: Int { verifiedQuality ?? (source == .red ? 3 : 1) }
}

struct SavedLyrics: Codable, Equatable {
    var hit: LyricHit
    let ttml: Data?
    let manual: Bool
    var shift = 0.0
    // Entries from 216/R1 have no token. A fresh edit is distinct even if
    // another editor later returns to exactly the same displayed offset.
    var editID: UUID? = nil
    var corrected: Bool { manual || shift != 0 }

    func decode(duration: Double) throws -> Lyrics {
        guard (-5...5).contains(shift), (1...3600).contains(duration) else { throw LookupFailure.invalid }
        switch hit.source {
        case .red:
            guard let ttml, let parts = TideTTML.parse(ttml), let score = Score(parts: parts, duration: duration) else {
                throw LookupFailure.invalid
            }
            return .timed(score)
        case .lib:
            // A damaged cache entry must not combine the identity of a matched
            // hit with the lyrics of a different version.
            guard let record = hit.record, record.trackName == hit.title,
                  record.artistName == hit.artist, record.duration == hit.duration else { throw LookupFailure.invalid }
            return try record.lyrics(duration: duration, manual: manual)
        }
    }
}

struct LyricSelection {
    var saved: SavedLyrics
    let lyrics: Lyrics

    var quality: Int {
        switch lyrics {
        case .instrumental: return 0
        case .plain: return 1
        case let .timed(score):
            // Keep surviving word timing ahead of a line-only alternative.
            // Only a complete document may stop the search early.
            if score.incomplete { return score.wordCoverage > 0 ? 2 : 1 }
            return score.wordCoverage == 1 ? 3 : 2
        }
    }

    func beats(_ other: LyricSelection, target: Double) -> Bool {
        if quality != other.quality { return quality > other.quality }
        if case let .timed(a) = lyrics, case let .timed(b) = other.lyrics {
            if a.wordCoverage != b.wordCoverage { return a.wordCoverage > b.wordCoverage }
            if a.hasVocalRoles != b.hasVocalRoles { return a.hasVocalRoles }
        }
        let a = saved.hit, b = other.saved.hit
        if a.source != b.source { return a.source == .red }
        return abs(a.duration - target) < abs(b.duration - target)
    }
}

struct LyricSearch {
    let http: LyricHTTP
    var authorize: LyricHTTP.Authorization?
    init(http: LyricHTTP = .shared) { self.http = http }

    private struct RowIfValid<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    private struct REDPage: Decodable {
        struct Row: Decodable {
            let title: String
            let artist: String
            let duration: Double
            let isrc: String
        }
        let hits: [RowIfValid<Row>]
    }

    // The local code is an untrusted hint. Never forward it to a
    // keyword endpoint or treat it alone as authority for a match.
    func recording(_ code: String, duration: Double, query: TrackQuery?, artist: String?,
                   original: TrackQuery?) async throws -> SearchOutcome {
        let data = try await http.recording(code, authorize: authorize)
        try Task.checkCancellation()
        guard let row = try? JSONDecoder().decode(REDPage.Row.self, from: data),
              row.isrc == code, let actual = TrackQuery(row.title, row.artist, row.duration),
              let suggested = TrackQuery.media(row.title, nil, duration) else { throw LookupFailure.invalid }
        let hit = LyricHit(source: .red, title: row.title, artist: row.artist,
                           duration: row.duration, isrc: code, record: nil)
        try Self.validateRecording(hit, actual: actual, duration: duration, query: query, artist: artist, original: original)
        // A manual lookup always presents an option, even on an exact match.
        return .options([hit], query ?? original ?? suggested)
    }

    // Both recording pickers use the same local gate. Automatic saving
    // additionally requires the full, unmodified document to match.
    static func validateRecording(_ hit: LyricHit, actual: TrackQuery, duration: Double,
                                  query: TrackQuery?, artist: String?, original: TrackQuery?) throws {
        guard TrackQuery.compatible(hit.duration, duration) else { throw LookupFailure.mismatch }
        if let original, !original.terms.preservesVersion(actual.terms) {
            // An artist prefix is not a version change. Only permit its
            // removal if the rest of the title, including the version, agrees.
            guard original.artist.isEmpty,
                  let pair = TideSearchHints.splitQuery(original.title, duration: duration),
                  pair.terms.song == actual.terms.song else { throw LookupFailure.mismatch }
        }
        // The catalog can spell the artist of a Cyrillic track in Latin
        // script (Кино / Kino). Allow only exact transliteration for this
        // explicitly confirmed ISRC route, never for automatic selection.
        func compatibleLead(_ requested: String?) -> Bool {
            guard let requested, let lead = actual.terms.credits.first, !lead.isEmpty else { return false }
            if requested == lead { return true }
            let latin = requested.utf8.allSatisfy { $0 < 128 } ? requested : lead
            let local = latin == requested ? lead : requested
            guard latin.count >= 3, latin.utf8.allSatisfy({ $0 < 128 }),
                  local.range(of: #"^[\p{Cyrillic}0-9]+$"#, options: .regularExpression) != nil,
                  let roman = local.applyingTransform(.toLatin, reverse: false) else { return false }
            return LyricHit.key(roman) == latin
        }
        if let artist, !TideSearchHints.isMissingArtist(artist),
           !compatibleLead(TideSongTags("", artist).credits.first) {
            throw LookupFailure.mismatch
        }
        if let submitted = query ?? original {
            let pair = submitted.artist.isEmpty ? TideSearchHints.splitQuery(submitted.title, duration: duration) : nil
            let source = submitted.sameLocalTitle(actual) ? submitted : pair ?? submitted
            let guests = source.terms.credits.dropFirst(source.artist.isEmpty ? 0 : 1)
            guard source.duration == duration,
                  source.terms.preservesVersion(actual.terms),
                  source.artist.isEmpty || compatibleLead(source.terms.credits.first),
                  guests.allSatisfy(actual.terms.credits.contains) else {
                throw LookupFailure.mismatch
            }
            // Series names such as "… 3 Song - Die In A Fire" may contain
            // the actual title in a suffix. Do not equate any album hit.
            let alias = TrackQuery.seriesTitle(source.terms.title)
                && source.terms.title.contains(" - ")
                && source.alternatives(TideSearchHints(), pair: nil).first.map {
                    $0.expected.sameLocalTitle(actual)
                        || (source.incompleteTitle && hit.supports($0.expected, original: source))
                } == true
            guard source.sameLocalTitle(actual) || alias else { throw LookupFailure.mismatch }
        }
    }

    func candidates(_ query: TrackQuery, from source: LyricProvider, manual: Bool = false) async throws -> [LyricHit] {
        let data = try await http.get(source, query, authorize: authorize)
        let decoder = JSONDecoder()
        let hits: [LyricHit]
        switch source {
        case .red:
            guard let page = try? decoder.decode(REDPage.self, from: data) else { throw LookupFailure.invalid }
            hits = page.hits.prefix(30).compactMap(\.value).compactMap {
                guard (try? source.request(query, isrc: $0.isrc)) != nil else { return nil }
                return LyricHit(source: source, title: $0.title, artist: $0.artist, duration: $0.duration, isrc: $0.isrc, record: nil)
            }
        case .lib:
            guard let records = try? decoder.decode([RowIfValid<LRCLibRecord>].self, from: data) else { throw LookupFailure.invalid }
            hits = try records.prefix(20).compactMap(\.value).compactMap { record in
                try Task.checkCancellation()
                guard let lyrics = try? record.lyrics(duration: query.duration, manual: manual) else { return nil }
                var hit = LyricHit(source: source, title: record.trackName, artist: record.artistName,
                                   duration: record.duration, isrc: nil, record: record)
                if manual, case let .timed(score) = lyrics, let inner = score.lyricsfileDuration,
                   !TrackQuery.compatible(inner, query.duration) {
                    hit.alternateDuration = inner
                }
                let saved = SavedLyrics(hit: hit, ttml: nil, manual: manual)
                hit.verifiedQuality = LyricSelection(saved: saved, lyrics: lyrics).quality
                return hit
            }
        }
        let valid = hits.filter { TrackQuery($0.title, $0.artist, $0.duration) != nil }
        return ranked(valid, for: query)
    }

    private func ranked(_ hits: [LyricHit], for query: TrackQuery, possibleGuest: TrackQuery? = nil) -> [LyricHit] {
        let ranked = hits.map { hit -> (hit: LyricHit, rank: Int) in
            let original = hit.comparison(query)
            // Preserve exact matches. In the manual picker put a corroborated
            // guest above partial hits (including a solo recording) before
            // applying the result cap. It still needs explicit confirmation.
            if original.complete { return (hit, 17) }
            if let possibleGuest {
                let recovered = hit.comparison(possibleGuest)
                if recovered.complete { return (hit, 16) }
                if query.artist.isEmpty, recovered.lead && recovered.duration && recovered.title { return (hit, 15) }
            }
            if query.artist.isEmpty, original.title && original.duration {
                let credit = query.terms.credits
                let extra = !credit.isEmpty && credit.allSatisfy(TideSongTags(hit.title, hit.artist).credits.contains)
                return (hit, 8 + (extra ? 2 : 0) + (abs(hit.duration - query.duration) <= 1 ? 1 : 0))
            }
            return (hit, original.rank)
        }
        return ranked.sorted { a, b in
            if a.rank != b.rank { return a.rank > b.rank }
            if a.hit.preferredQuality != b.hit.preferredQuality { return a.hit.preferredQuality > b.hit.preferredQuality }
            // The same tie breaker applies to solo, group and partial
            // matches. Metadata strength and timing quality still come first.
            if a.hit.source != b.hit.source { return a.hit.source == .red }
            return abs(a.hit.duration - query.duration) < abs(b.hit.duration - query.duration)
        }.map(\.hit)
    }

    func load(_ hit: LyricHit, query: TrackQuery, manual: Bool) async throws -> LyricSelection {
        try Task.checkCancellation()
        guard manual || hit.matches(query) else { throw LookupFailure.mismatch }
        var ttml: Data?
        if hit.source == .red {
            guard let isrc = hit.isrc else { throw LookupFailure.invalid }
            ttml = try await http.get(.red, query, isrc: isrc, authorize: authorize)
        }
        let saved = SavedLyrics(hit: hit, ttml: ttml, manual: manual)
        return try LyricSelection(saved: saved, lyrics: saved.decode(duration: query.duration))
    }

    // Some multi-credit documents are indexed only by selected keywords at
    // RED. After the original lookup, try one shorter query before accepting
    // a matching but unlabelled LRCLIB transcript. This changes retrieval
    // only: never compare against shortened terms, including in the picker.
    func vocalQuery(_ original: TrackQuery) -> TrackQuery? {
        let terms = original.terms
        guard terms.artists.count > 1, !terms.inferredGuests, let lead = terms.artists.first else { return nil }
        let pieces = terms.title.split(whereSeparator: { $0.isWhitespace })
        let keywords: String
        if pieces.count >= 3, let first = pieces.first, let last = pieces.last,
           first.count > 1, last.count > 1, pieces.allSatisfy({ $0.allSatisfy(\.isLetter) }) {
            keywords = String(first) + " " + String(last)
        } else {
            keywords = terms.title
        }
        return TrackQuery(keywords, lead, original.duration)
    }

    // Try both services in sequence. Even when a shorter query retrieves a
    // hit, always check it against the original tags before selecting/saving.
    func search(_ query: TrackQuery, manual: Bool, hints: TideSearchHints = TideSearchHints(),
                quota: TideLookupQuota = TideLookupQuota(), suggestionsOnly: Bool = false) async throws -> SearchOutcome {
        var client = self
        let check = authorize
        client.authorize = {
            try await check?()
            try await quota.take()
        }
        return try await client.perform(query, manual: manual, hints: hints, suggestionsOnly: suggestionsOnly)
    }

    private func perform(_ query: TrackQuery, manual: Bool, hints: TideSearchHints, suggestionsOnly: Bool) async throws -> SearchOutcome {
        // An inferred guest in an unlabeled group must be confirmed.
        if !manual && !query.artist.isEmpty && query.terms.inferredGuests { throw LookupFailure.mismatch }
        let pair = query.discoveryPair(hints)
        let expected = pair ?? query
        var options: [LyricHit] = []
        var best: LyricSelection?
        var failure: LookupFailure?
        var skip = Set<LyricProvider>()
        var redQueries = Set<String>()
        var redMatch = false
        let picker = manual || suggestionsOnly || query.artist.isEmpty
        var suggestions: [LyricHit] = []
        let album = query.albumVariant
        // A series title and the alternate name concatenated together
        // cannot retrieve an individually indexed recording. Try the
        // original first, then its actual suffix without feature credits.
        var attempts = album != nil && query.terms.title.contains(" - ") ? [query] : query.variants
        let guest = manual && album == nil ? query.possibleGuest : nil
        if let guest { attempts.append(guest.request) }
        // A catalog can index a Cyrillic song under Latin credits or vice
        // versa. Retry the title only, but validate against the full track.
        if !picker, !query.incompleteTitle, query.terms.song.count >= 4,
           query.terms.title.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil,
           query.terms.artists.count > 1 || query.artist.lowercased().contains(" и "),
           let titleOnly = TrackQuery.media(query.terms.title, nil, query.duration),
           !attempts.contains(titleOnly) {
            attempts.append(titleOnly)
        }
        rounds: for attempt in attempts {
            for source in [LyricProvider.red, .lib] {
                try Task.checkCancellation()
                if skip.contains(source) { continue }
                do {
                    if source == .red { redQueries.insert(attempt.keywords) }
                    let hits = try await candidates(attempt, from: source, manual: manual)
                    if source == .red, hits.contains(where: { $0.matches(expected) }) { redMatch = true }
                    if picker {
                        for hit in hits {
                            if !manual || query.incompleteTitle {
                                guard hit.supports(query, original: query, pair: pair)
                                    || pair.map({ hit.supports($0, original: query, pair: $0) }) == true else { continue }
                            } else if !TideSongTags(hit.title, hit.artist).preservesVersion(query.terms) {
                                continue
                            }
                            // A broader query must still agree on lead artist and duration.
                            if let guest, attempt == guest.request {
                                guard hit.comparison(guest.expected).complete else { continue }
                            } else if !query.artist.isEmpty && !hit.comparison(query).offer(expanded: attempt != query) {
                                continue
                            }
                            if !options.contains(where: { $0.sameRecord(as: hit) }) { options.append(hit) }
                        }
                        continue
                    }
                    for hit in hits where !hit.matches(query) && hit.supports(query, original: query) {
                        if !suggestions.contains(where: { $0.sameRecord(as: hit) }) { suggestions.append(hit) }
                    }
                    let eligible = hits.filter { $0.matches(query) }
                    if !hits.isEmpty && eligible.isEmpty && failure == nil { failure = .mismatch }
                    for hit in eligible.prefix(source == .red ? 2 : 20) {
                        do {
                            let found = try await load(hit, query: query, manual: false)
                            if let previous = best, !found.beats(previous, target: query.duration) { continue }
                            best = found
                            if found.quality == 3 {
                                if source == .lib { break }
                                if case let .timed(score) = found.lyrics, score.hasVocalRoles || query.terms.artists.count == 1 {
                                    return .selected(found)
                                }
                            }
                        } catch let error as LookupFailure {
                            failure = error
                            if error == .offline { break rounds }
                            if case .limited = error { skip.insert(source); break }
                            if error == .unavailable { skip.insert(source); break }
                        }
                    }
                } catch let error as LookupFailure {
                    if failure == nil || failure == .mismatch || failure == .missing { failure = error }
                    if error == .offline { break rounds }
                    if error != .missing { skip.insert(source) }
                }
            }
            if best != nil || options.contains(where: { $0.comparison(expected).complete }) { break }
        }
        try Task.checkCancellation()
        let matchedLibrary = best?.saved.hit.source == .lib || options.contains { $0.source == .lib && $0.matches(expected) }
        var probes: [TrackQuery] = []
        if let joined = expected.joinedApostrophe { probes.append(joined) }
        if matchedLibrary, let compact = vocalQuery(expected) ?? expected.variants.dropFirst().first ?? pair {
            probes.append(compact)
        }
        for compact in probes {
            if redMatch || skip.contains(.red) || failure == .offline { break }
            guard redQueries.insert(compact.keywords).inserted else { continue }
            do {
                let hits = try await candidates(compact, from: .red, manual: manual)
                let exact = ranked(hits.filter { hit in
                    if picker, expected.artist.isEmpty {
                        return hit.supports(expected, original: query) && hit.comparison(expected).title
                    }
                    return hit.matches(expected)
                }, for: expected)
                if picker {
                    if !exact.isEmpty { redMatch = true }
                    for hit in exact where !options.contains(where: { $0.sameRecord(as: hit) }) {
                        options.append(hit)
                    }
                } else if let hit = exact.first {
                    let vocal = try await load(hit, query: query, manual: false)
                    redMatch = true
                    if best.map({ vocal.beats($0, target: query.duration) }) ?? true { best = vocal }
                }
            } catch let error as LookupFailure {
                // A failed optional lookup cannot invalidate a verified match.
                if error != .missing { skip.insert(.red) }
                if error == .offline || failure == nil { failure = error }
            }
            try Task.checkCancellation()
        }
        if let best { return .selected(best) }

        // Do not feed derived titles back into automatic validation.
        // Discover alternatives from a suffix, album, brackets or embedded
        // tags. Keep the original query for the explicit confirmation.
        if !picker { options = suggestions }
        if !options.contains(where: { $0.matches(expected) }), failure != .offline {
            var extra = query.alternatives(hints, pair: pair)
            if let album { extra.insert((album, album), at: min(1, extra.count)) }
            alternatives: for (variant, expected) in extra.prefix(4) where !attempts.contains(variant) {
                try Task.checkCancellation()
                let isAlbum = variant == album
                let before = options.count
                for source in [LyricProvider.red, .lib] where !skip.contains(source) {
                    if isAlbum && source == .red { continue }
                    do {
                        let found = try await candidates(variant, from: source, manual: manual)
                        for hit in found where hit.supports(expected, original: query, pair: pair, album: isAlbum) {
                            if !options.contains(where: { $0.sameRecord(as: hit) }) { options.append(hit) }
                        }
                    } catch let error as LookupFailure {
                        if error == .offline { failure = error; break alternatives }
                        if error != .missing { skip.insert(source); failure = error }
                    }
                }
                if options.count > before { break }
            }
        }
        try Task.checkCancellation()
        if !options.isEmpty {
            var ordered = ranked(options, for: query, possibleGuest: pair ?? guest?.expected)
            // TTML in a search result is a format claim. Verify the leading
            // document before comparing its actual timing with an equivalent
            // library result. A broken response cannot outrank valid lyrics.
            if let head = ordered.first, head.source == .red,
               ordered.contains(where: { $0.source == .lib }), !skip.contains(.red), failure != .offline {
                do {
                    let checked = try await load(head, query: query, manual: true)
                    ordered[0].verifiedQuality = checked.quality
                } catch is LookupFailure {
                    ordered[0].verifiedQuality = 0
                }
                ordered = ranked(ordered, for: query, possibleGuest: pair ?? guest?.expected)
            }
            try Task.checkCancellation()
            return .options(Array(ordered.prefix(50)), query)
        }
        throw failure ?? LookupFailure.missing
    }
}

enum SearchOutcome {
    case selected(LyricSelection)
    case options([LyricHit], TrackQuery)
}
