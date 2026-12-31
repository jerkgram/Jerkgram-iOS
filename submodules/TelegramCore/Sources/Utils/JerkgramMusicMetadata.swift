import Foundation

/// A document can supply catalog metadata. A filename can only help label a
/// track on this device. Callers must never substitute a chat or sender name.
public struct JerkgramMusicMetadata: Equatable {
    public let title: String?
    public let artist: String?
    public let documentTitle: String?
    public let documentArtist: String?

    private static func key(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .filter { $0.isLetter || $0.isNumber }
    }

    private static let missing: Set<String> = ["", "unknown"]
    private static let absentArtist: Set<String> = [
        "нетавтора", "безавтора", "исполнительотсутствует", "авторнеизвестен",
        "artistnotset", "artistnotavailable", "artistnotfound", "missingartist", "unknownauthor", "notavailable",
        "unknownartist", "artistunknown", "noartist", "unknownperformer", "unknownartists", "unspecifiedartist",
        "нетисполнителя", "нетартиста", "безисполнителя", "неизвестныйисполнитель", "неизвестныйартист",
        "исполнительнеизвестен", "артистнеизвестен", "исполнительнеуказан", "неизвестныйавтор",
        "невідомийвиконавець", "немаєвиконавця", "невідомийартист", "unbekannterinterpret", "unbekannterkünstler",
        "artisteinconnu", "artistadesconocido", "artistadesconhecido", "artistasconosciuto", "bilinmeyensanatçı",
        "未知艺术家", "未知歌手", "不明なアーティスト", "알수없는아티스트"
    ]
    private static let absentTitle: Set<String> = [
        "названиенеуказано", "названиеотсутствует", "missingtitle", "titlenotset", "titreinconnu", "títulodesconocido",
        "unknowntitle", "unknowntrack", "unknownsong", "notitle", "нетназвания", "безназвания",
        "неизвестныйтрек", "неизвестнаякомпозиция", "неизвестнаяпесня", "названиенеизвестно", "безназви"
    ]

    private static func missingField(_ value: String) -> Bool {
        guard value.utf8.count <= 240, !value.contains("\u{fffd}"),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return true }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping.lowercased() {
        case "n/a", "n.a.", "<null>", "(null)", "[null]": return true
        default: return false
        }
    }

    public static func isMissingArtist(_ value: String?) -> Bool {
        guard let value, !missingField(value) else { return true }
        let key = key(value)
        return missing.contains(key) || absentArtist.contains(key) || key == "неизвестно" || key == "неизвестен"
            || canonicalISRC(value) != nil
    }

    public static func isMissingTitle(_ value: String?) -> Bool {
        guard let value, !missingField(value) else { return true }
        let key = key(value)
        return missing.contains(key) || absentTitle.contains(key) || absentArtist.contains(key)
            || canonicalISRC(value) != nil
    }

    // Only the designated recording-code fields may supply this value.
    // Do not infer it from titles, file names, URLs or arbitrary comments.
    public static func canonicalISRC(_ text: String?) -> String? {
        guard let text, (12...64).contains(text.utf8.count),
              text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\0"))).uppercased()
        guard (value.utf8.count == 12 && value.range(of: "^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$", options: .regularExpression) != nil)
                || (value.utf8.count == 15 && value.range(of: "^[A-Z]{2}-[A-Z0-9]{3}-[0-9]{2}-[0-9]{5}$", options: .regularExpression) != nil)
        else { return nil }
        return value.replacingOccurrences(of: "-", with: "")
    }

    // Match the same separators as the local catalog search. Bare hyphens
    // are part of names. A number alone can be a genuine short song title.
    private static let separator = try! NSRegularExpression(pattern: #"\s+[-‐‑−]\s+|\s*[—–]\s*"#)
    private static let numbered = try! NSRegularExpression(
        pattern: #"^(?:audio|file|track|voice|document|telegram|download|untitled|трек|аудио)[\s._-]*\d+$|^\d{7,}$"#,
        options: .caseInsensitive)
    private static let unsafe = try! NSRegularExpression(
        pattern: #"[\\@]|://|^/|(?:^|\s)(?:www\.|t\.me/|tg:|file:|\.\./)"#, options: .caseInsensitive)
    private static let audio = try! NSRegularExpression(
        pattern: #"\.(?:mp3|m4a|flac|aac|ogg|opus|wav|alac|aiff?|wma|mp4|m4b)$"#, options: .caseInsensitive)

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public static func hasAudioExtension(_ text: String) -> Bool {
        text.contains(".") && matches(audio, text.precomposedStringWithCompatibilityMapping)
    }

    private static func pair(_ text: String) -> (prefix: String, suffix: String)? {
        guard let match = separator.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let prefix = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let suffix = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard prefix.contains(where: \.isLetter), !suffix.isEmpty else { return nil }
        return (prefix, suffix)
    }

    private static func withoutPlaceholderPrefix(_ value: String) -> String? {
        var title = value
        while let parts = pair(title), isMissingArtist(parts.prefix) ||
            matches(numbered, parts.prefix.precomposedStringWithCompatibilityMapping) {
            title = parts.suffix
            let normalized = title.precomposedStringWithCompatibilityMapping
            guard !isMissingTitle(title), !matches(numbered, normalized), !matches(unsafe, normalized) else { return nil }
        }
        return title
    }

    // Some exporters insert WORD JOINER between every two visible letters.
    // Bound the input first, then validate the visible text as usual, including
    // URL, handle, path, length and control-character checks. Keep ZWJ intact.
    private static func unjoined(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 1024 else { return nil }
        guard value.unicodeScalars.contains("\u{2060}") else { return value }
        return value.replacingOccurrences(of: "\u{2060}", with: "", options: .literal)
    }

    /// Keep a safe filename extension until its origin has been recorded.
    /// This also makes normalization safe when several consumers see a value.
    public static func descriptor(_ value: String?, artist: Bool) -> String? {
        guard let value = unjoined(value) else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(artist ? isMissingArtist(text) : isMissingTitle(text)) else { return nil }
        let normalized = text.precomposedStringWithCompatibilityMapping
        guard !matches(numbered, normalized), !matches(unsafe, normalized) else { return nil }
        if matches(audio, normalized) {
            return !artist && filenameStem(text) != nil ? text : nil
        }
        return artist ? text : withoutPlaceholderPrefix(text)
    }

    /// Accept plain audio basenames, never a path, handle, tracking code or URL.
    public static func filenameStem(_ filename: String?) -> String? {
        guard let filename = unjoined(filename), filename.utf8.count <= 240 else { return nil }
        let name = filename.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        guard name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.range(of: #"[\\/#@?%=]|(?<!\boriginal sound by):|:(?!\s)|https?\.|\d{7,}|(?:^|\s)(?:www|t)\."#, options: [.regularExpression, .caseInsensitive]) == nil,
              let match = audio.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let ext = Range(match.range, in: name) else { return nil }
        let raw = String(name[..<ext.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard raw.contains(where: \.isLetter), !isMissingTitle(raw), !matches(numbered, raw),
              raw.range(of: #"^\w{0,2}\d{4,}|^(?:audio|file|track|voice|document|telegram|download|untitled|music)(?:[\s._-]*\d+)?$|\.[a-z0-9]{2,6}$"#,
                        options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let candidate = raw.replacingOccurrences(of: #"_+[-–—]_+"#, with: " - ", options: .regularExpression)
        let unnumbered = candidate.replacingOccurrences(of: #"^\d{1,2}(?:[.)]\s+|\s+-\s+)"#, with: "", options: .regularExpression)
        if candidate != unnumbered, pair(unnumbered) != nil { return withoutPlaceholderPrefix(unnumbered) }
        return withoutPlaceholderPrefix(candidate)
    }

    /// Pass the original audio attributes here, even if a separate UI already
    /// resolved a display label. Only remove an artist prefix confirmed by the
    /// independent artist field. A bare dash does not establish authorship.
    public static func clean(title: String?, artist: String?, filename: String? = nil) -> Self {
        let typed = descriptor(title, artist: false)
        let lead = descriptor(artist, artist: true)
        let fromFile = typed.flatMap { hasAudioExtension($0) ? filenameStem($0) : nil }
        let document = fromFile == nil ? typed : nil
        var label = document ?? fromFile ?? filenameStem(filename)
        if let lead {
            let artistKey = key(lead)
            while let current = label, let parts = pair(current), key(parts.prefix) == artistKey {
                label = descriptor(parts.suffix, artist: false)
            }
        }
        return Self(title: label, artist: lead, documentTitle: document, documentArtist: lead)
    }
}
