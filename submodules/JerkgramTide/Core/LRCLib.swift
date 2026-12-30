import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct TrackQuery: Equatable {
    let title: String
    let artist: String
    let duration: Double
    let terms: TideSongTags

    // A code embedded in a display field is neither trusted metadata
    // nor a keyword. Keep the original display tags outside this type.
    private static let codeToken = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\d])(?:ISRC[\s:=\-]*)?[a-z]{2}[- ]?[a-z0-9]{3}[- ]?\d{2}[- ]?\d{5}(?![\p{L}\d])"#)

    private static func removingCode(_ value: String) -> String? {
        guard value.utf8.count >= 12 else { return value }
        let source = value.precomposedStringWithCompatibilityMapping
        let range = NSRange(source.startIndex..., in: source)
        guard codeToken.firstMatch(in: source, range: range) != nil else { return value }
        let clean = codeToken.stringByReplacingMatches(in: source, range: range, withTemplate: " ")
            .replacingOccurrences(of: #"\(\s*\)|\[\s*\]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : clean
    }

    static func compatible(_ a: Double, _ b: Double) -> Bool {
        guard a.isFinite, b.isFinite else { return false }
        // Inclusive boundary, including fractional track lengths.
        return abs(a - b) <= 3 + max(a.ulp, b.ulp)
    }

    init?(_ title: String?, _ artist: String?, _ duration: Double, titleOnly: Bool = false) {
        func valid(_ field: String?) -> String? {
            guard let field = field?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (1...240).contains(field.utf8.count), field.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            // Validate before the first raw request. Compatibility characters
            // and enclosing punctuation must not hide a handle, URL or path.
            let normalized = field.precomposedStringWithCompatibilityMapping.lowercased()
            guard !normalized.contains("://"), !normalized.contains("@"), !normalized.contains("\\"),
                  !normalized.hasPrefix("/"),
                  normalized.range(of: #"(?:^|[^\p{L}\p{N}])(?:www\.|t\.me/|tg:|file:|/\S)"#, options: .regularExpression) == nil,
                  !["unknown", "unknown artist", "неизвестный исполнитель"].contains(normalized) else { return nil }
            return Self.removingCode(field)
        }
        guard let title = valid(title), let artist = titleOnly && artist == nil ? "" : valid(artist), (1...3600).contains(duration) else { return nil }
        guard !TideSearchHints.isMissingTitle(title),
              artist.isEmpty || !TideSearchHints.isMissingArtist(artist) else { return nil }
        self.title = title
        self.artist = artist
        self.duration = duration
        self.terms = TideSongTags(title, artist)
    }
}

enum LookupFailure: Error, Equatable {
    case offline, missing, invalid, mismatch, unavailable, oversized
    case limited(Int)

    func text(_ labels: TideLanguage) -> String {
        switch self {
        case .offline: return labels("Сеть недоступна. Повторите позже.", "You’re offline. Try again later.")
        case .missing: return labels("Текст не найден. Проверьте название и исполнителя.", "No lyrics found. Check the title and artist.")
        case .invalid: return labels("Не удалось прочитать разметку.", "Couldn’t read the lyrics format.")
        case .mismatch: return labels("Другая запись или длительность. Уточните данные.", "The track or duration doesn’t match. Check the details.")
        case .unavailable: return labels("Сервис временно недоступен.", "Service temporarily unavailable.")
        case .oversized: return labels("Ответ слишком большой.", "The response is too large.")
        case let .limited(s): return labels("Повторите через \(s) с.", "Try again in \(s) s.")
        }
    }
}

struct LRCLibRecord: Codable, Equatable {
    var id: Int? = nil
    let trackName: String
    let artistName: String
    let duration: Double
    let instrumental: Bool?
    let hasWordSync: Bool?
    let lyricsfile: String?
    let syncedLyrics: String?
    let plainLyrics: String?

    func lyrics(duration: Double, manual: Bool = false) throws -> Lyrics {
        if instrumental == true { return .instrumental }
        let expected = TrackQuery(trackName, artistName, self.duration)
        let document = expected.flatMap { expected in
            lyricsfile.flatMap { WordDocument.parse($0, duration: duration, expected: expected, manual: manual) }
        }
        // Preserve the verified rows of a partially damaged word document.
        // A bad cue or an unplayable tail may only affect that part of the song.
        if let document, !document.incomplete || document.lines.contains(where: { !$0.words.isEmpty }) {
            return .timed(document)
        }
        if let syncedLyrics, var score = Score.lrc(syncedLyrics, duration: duration) {
            if let document {
                score.issues.formUnion(document.issues)
            } else if lyricsfile != nil {
                score.issues.insert(.rejectedDocument)
            }
            if lyricsfile != nil { score.issues.insert(.usedLRC) }
            return .timed(score)
        }
        if let document { return .timed(document) }
        if let plainLyrics, plainLyrics.utf8.count <= 131072 {
            let lines = plainLyrics.components(separatedBy: .newlines).filter { !$0.isEmpty }
            if (1...2000).contains(lines.count), lines.allSatisfy({ $0.utf8.count <= 2048 }) { return .plain(lines) }
        }
        throw LookupFailure.invalid
    }
}

// A single request with a hard limit on the decompressed bytes.
final class LyricsRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let limit = 2_097_152
    private var body = Data()
    private var failure: LookupFailure?
    private var completion: ((Result<Data, Error>) -> Void)?
    private let expected: String

    private init(_ expected: String) { self.expected = expected }

    static func fetch(_ request: URLRequest) async throws -> Data {
        let delegate = LyricsRequest(request.value(forHTTPHeaderField: "Accept") ?? "")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                delegate.install(continuation, task: task)
            }
        }, onCancel: { task.cancel() })
    }

    private let lock = NSLock()
    private var earlyResult: Result<Data, Error>?

    private func install(_ continuation: CheckedContinuation<Data, Error>, task: URLSessionDataTask) {
        lock.lock()
        if let result = earlyResult {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            completion = { continuation.resume(with: $0) }
            lock.unlock()
            task.resume()
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let callback = completion
        completion = nil
        if callback == nil { earlyResult = result }
        lock.unlock()
        callback?(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func retryDelay(_ header: String?, now: Date) -> Int {
        guard let header else { return 60 }
        if let seconds = Int(header), seconds > 0 { return seconds }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = format.date(from: header) else { return 60 }
        return max(1, Int(ceil(date.timeIntervalSince(now))))
    }

    static func validate(_ response: URLResponse, expected: String) -> LookupFailure? {
        guard let http = response as? HTTPURLResponse else { return .invalid }
        switch http.statusCode {
        case 200:
            guard http.mimeType?.lowercased() == expected else { return .invalid }
            return http.expectedContentLength > limit ? .oversized : nil
        case 404: return .missing
        case 429, 503: return .limited(retryDelay(http.value(forHTTPHeaderField: "Retry-After"), now: Date()))
        default: return .unavailable
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        failure = Self.validate(response, expected: expected)
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= Self.limit - body.count else {
            failure = .oversized
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure { finish(.failure(failure)); return }
        if let error {
            let code = (error as? URLError)?.code
            if code == .cancelled { finish(.failure(CancellationError())); return }
            let offline = code == .notConnectedToInternet || code == .networkConnectionLost
            finish(.failure(offline ? LookupFailure.offline : LookupFailure.unavailable))
        } else {
            finish(.success(body))
        }
    }
}
