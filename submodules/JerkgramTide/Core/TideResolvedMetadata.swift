import Foundation

/// A display value is not a recording identifier. Only document attributes
/// and embedded tags may supply typed lookup fields, never a filename.
struct TideResolvedMetadata: Equatable {
    var title: String?
    var artist: String?
    var catalog: TrackQuery?
    var conflict = false
}

extension TideSearchHints {
    func resolve(title rawTitle: String?, artist rawArtist: String?, duration: Double = 1) -> TideResolvedMetadata {
        var label = Self.descriptor(rawTitle, artist: false)
        let original = Self.descriptor(rawArtist, artist: true)
        let embedded = Self.descriptor(title, artist: false)
        let byline = Self.descriptor(artist, artist: true)
        // Untitled can be the genuine name of a recording. Prefer a real
        // embedded pair over this fallback only when the byline is absent.
        if original == nil, embedded != nil, byline != nil, let value = label,
           LyricHit.key(value) == "untitled" { label = nil }
        let filenameTitle = Self.stem(label)
        let name = filenameTitle ?? label
        let separateTitle = name.flatMap { Self.splitQuery($0, duration: duration) }
        let redundant = name.map { LyricHit.key($0) } == original.map { LyricHit.key($0) }
        let originalLead = redundant && byline != nil ? nil : original
        let lead = originalLead ?? byline
        let document = TrackQuery.media(filenameTitle == nil ? name : nil, originalLead, duration)
        let local = TrackQuery.media(embedded, byline ?? originalLead, duration)
        let compared = TrackQuery.media(name, lead, duration)
        let taggedLead = byline.flatMap { TrackQuery.media("Title", $0, duration) }
        let statedLead = originalLead.flatMap { TrackQuery.media("Title", $0, duration) }
        let sameArtist = statedLead == nil || taggedLead == nil || statedLead?.terms.credits.first == taggedLead?.terms.credits.first
        let sameSong: Bool
        if let compared, let local {
            sameSong = compared.sameLocalTitle(local) || local.sameLocalTitle(compared)
                || (separateTitle?.terms.song == local.terms.song && lead == nil)
        } else {
            sameSong = true
        }
        let conflicting = !sameArtist || !sameSong
        var result = TideResolvedMetadata(title: name, artist: originalLead, catalog: document, conflict: conflicting)
        if conflicting {
            result.catalog = nil
            return result
        }
        if let local, name == nil || filenameTitle != nil || compared?.truncated == true {
            result.title = local.title
        }
        if let taggedLead, result.artist == nil, !taggedLead.artist.isEmpty {
            result.artist = taggedLead.artist
        }

        // A label like "Artist — Song" alone cannot establish authorship.
        // Confirm the two parts independently before changing the display.
        if let pair = separateTitle,
           (pair.terms.song == local?.terms.song || pair.terms.credits.first == statedLead?.terms.credits.first ||
               pair.terms.credits.first == taggedLead?.terms.credits.first),
           lead == nil || pair.terms.credits.first == (statedLead ?? taggedLead)?.terms.credits.first {
            result.artist = result.artist ?? pair.artist
            result.title = local?.terms.song == pair.terms.song ? local?.title : pair.title
        }
        // Never feed filename evidence into automatic artwork or lyrics.
        if let local, document == nil || document?.truncated == true || document?.artist.isEmpty == true {
            result.catalog = local
        } else if let document, document.artist.isEmpty, let byline {
            result.catalog = TrackQuery.media(document.title, byline, duration)
        }
        if let file = Self.stem(filename).flatMap({ Self.splitQuery($0, duration: duration) }) {
            let artistMatches = result.artist.flatMap { TrackQuery.media("Title", $0, duration) }?.terms.credits.first == file.terms.credits.first
            if result.title == nil && artistMatches {
                result.title = file.title
            } else if let source = TrackQuery.media(result.title, result.artist, duration), source.sameLocalTitle(file) {
                if result.artist == nil { result.artist = file.artist }
                if source.truncated && (result.artist == file.artist || artistMatches) { result.title = file.title }
            }
        }
        if result.title == nil { result.title = Self.stem(filename) }
        return result
    }
}

extension TrackQuery {
    var truncated: Bool { title.hasSuffix("…") || title.hasSuffix("...") }
}
