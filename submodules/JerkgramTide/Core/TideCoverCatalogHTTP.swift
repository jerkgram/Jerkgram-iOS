import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Separate services and cooldowns from lyrics. No cache of account data.
/// Each picker or consented automatic lookup owns a cancellable request.
/// Nothing is initiated by constructing this transport.
actor TideCoverHTTP {
    static let shared = TideCoverHTTP()
    typealias Transfer = @Sendable (URLRequest, TideCoverEndpoint) async throws -> Data
    private let transfer: Transfer
    private var active = [Bool: Int]()
    private var next = [Bool: UInt64]()
    private var blocked = [Bool: UInt64]()

    init(transfer: @escaping Transfer = { try await TideCoverDownload.fetch($0, $1) }) {
        self.transfer = transfer
    }

    private func reserve(_ metadata: Bool) async throws {
        while true {
            try Task.checkCancellation()
            let now = DispatchTime.now().uptimeNanoseconds
            if let until = blocked[metadata], until > now {
                throw LookupFailure.limited(Int((until - now + 999_999_999) / 1_000_000_000))
            }
            if let until = next[metadata], until > now {
                try await Task.sleep(nanoseconds: until - now)
            } else if active[metadata, default: 0] >= (metadata ? 1 : 3) {
                try await Task.sleep(nanoseconds: 80_000_000)
            } else {
                active[metadata, default: 0] += 1
                next[metadata] = now + (metadata ? 1_100_000_000 : 200_000_000)
                return
            }
        }
    }

    func read(_ endpoint: TideCoverEndpoint) async throws -> Data {
        let request = try endpoint.request()
        let metadata = endpoint.isMetadata
        for attempt in 0...1 {
            try await reserve(metadata)
            do {
                defer { active[metadata, default: 0] -= 1 }
                try Task.checkCancellation()
                let result = try await transfer(request, endpoint)
                try Task.checkCancellation()
                guard result.count <= endpoint.limit else { throw LookupFailure.oversized }
                return result
            } catch TideCoverService.busy(let wait, let temporary) {
                let delay = UInt64(max(1, min(wait, Int(Int32.max)))) * 1_000_000_000
                let until = DispatchTime.now().uptimeNanoseconds + delay
                blocked[metadata] = max(until, blocked[metadata] ?? 0)
                guard metadata && temporary && attempt == 0 && wait <= 3 else {
                    throw LookupFailure.limited(wait)
                }
                // MusicBrainz can return 503 with Retry-After: 1 even on a
                // single request from a shared IP. Retry once, never on 429.
                try await Task.sleep(nanoseconds: delay + 150_000_000)
            }
        }
        throw LookupFailure.unavailable
    }
}

enum TideCoverService: Error {
    case busy(Int, temporary: Bool)
}

enum TideCoverEndpoint: Sendable {
    case search(String)
    case releases(String)
    case front(String, large: Bool)

    var isMetadata: Bool {
        if case .front = self { return false }
        return true
    }

    var limit: Int {
        switch self {
        case .front(_, let large): return large ? 4_194_304 : 524_288
        default: return 1_048_576
        }
    }

    static func mbid(_ id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    private func get(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue(LyricProvider.agent, forHTTPHeaderField: "User-Agent")
        request.setValue(isMetadata ? "application/json" : "image/jpeg", forHTTPHeaderField: "Accept")
        return request
    }

    func request() throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "musicbrainz.org"
        switch self {
        case let .search(expression):
            url.path = "/ws/2/recording"
            url.queryItems = [URLQueryItem(name: "query", value: expression),
                              URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "12")]
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        case let .releases(id):
            guard Self.mbid(id) else { throw LookupFailure.invalid }
            url.path = "/ws/2/release"
            url.queryItems = [URLQueryItem(name: "recording", value: id), URLQueryItem(name: "inc", value: "release-groups"),
                              URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "100")]
        case let .front(id, large):
            guard Self.mbid(id) else { throw LookupFailure.invalid }
            url.host = "coverartarchive.org"
            url.path = "/release/\(id)/front-\(large ? 1200 : 250)"
        }
        guard let address = url.url else { throw LookupFailure.invalid }
        return get(address)
    }

    /// The API links themselves are never fetched. Resolve only CAA's
    /// HTTPS front -> archive.org download -> numbered replica chain,
    /// bound to the selected release and thumbnail size. Rebuild headers.
    func redirect(_ target: URL?) -> URLRequest? {
        guard case let .front(id, large) = self, Self.mbid(id), let target,
              target.absoluteString.utf8.count <= 512,
              let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.port == nil, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let host = parts.host else { return nil }
        let prefix: String
        if host == "archive.org" {
            prefix = "/download/"
        } else {
            guard host.range(of: #"^(?:ia|dn)[0-9]{4,8}\.(?:us|ca|eu)\.archive\.org$"#,
                             options: .regularExpression) != nil else { return nil }
            prefix = "/[0-9]{1,3}/items/"
        }
        let size = large ? 1200 : 250
        let path = "^\(prefix)mbid-\(id)/mbid-\(id)-[0-9]{1,20}_thumb\(size)\\.jpg$"
        guard parts.percentEncodedPath.range(of: path, options: .regularExpression) != nil else { return nil }
        return get(target)
    }

    func responseError(_ response: URLResponse) -> Error? {
        guard let info = response as? HTTPURLResponse else { return LookupFailure.invalid }
        switch info.statusCode {
        case 200:
            guard info.mimeType?.lowercased() == (isMetadata ? "application/json" : "image/jpeg") else {
                return LookupFailure.invalid
            }
            if info.expectedContentLength > Int64(limit) { return LookupFailure.oversized }
            return nil
        case 404: return LookupFailure.missing
        case 429, 503:
            let seconds = LyricsRequest.retryDelay(info.value(forHTTPHeaderField: "Retry-After"), now: Date())
            return TideCoverService.busy(seconds, temporary: info.statusCode == 503)
        default: return LookupFailure.unavailable
        }
    }
}

/// One ephemeral connection pool for this public service. The delegate
/// retains only active transfers. No cookies, credentials, history or
/// account fields. Repeated previews can reuse connections without tearing
/// down a URLSession from within its own delegate callback.
private final class TideCoverDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let shared = TideCoverDownload()
    private static let pool: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: shared, delegateQueue: nil)
    }()

    private final class Flight: @unchecked Sendable {
        let endpoint: TideCoverEndpoint
        // Mutable delegate fields are confined to the serial URLSession queue.
        var redirects = 0
        var failure: Error?
        var body = Data()
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var cancelled = false
        private var continuation: CheckedContinuation<Data, Error>?

        init(_ endpoint: TideCoverEndpoint) { self.endpoint = endpoint }

        func start(_ request: URLRequest, completion: CheckedContinuation<Data, Error>) {
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                completion.resume(throwing: CancellationError())
                return
            }
            let transfer = pool.dataTask(with: request)
            task = transfer
            continuation = completion
            shared.attach(self, to: transfer)
            transfer.resume()
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = task
            lock.unlock()
            current?.cancel()
        }

        func finish(_ error: Error?) {
            lock.lock()
            let completion = continuation
            continuation = nil
            task = nil
            let stopped = cancelled
            lock.unlock()
            if stopped { completion?.resume(throwing: CancellationError()) }
            else if let problem = failure ?? error { completion?.resume(throwing: problem) }
            else { completion?.resume(returning: body) }
        }
    }

    private let lock = NSLock()
    private var active = [Int: Flight]()

    private func attach(_ flight: Flight, to task: URLSessionTask) {
        lock.lock()
        active[task.taskIdentifier] = flight
        lock.unlock()
    }

    private func flight(_ task: URLSessionTask, finished: Bool = false) -> Flight? {
        lock.lock()
        defer { lock.unlock() }
        if finished { return active.removeValue(forKey: task.taskIdentifier) }
        return active[task.taskIdentifier]
    }

    static func fetch(_ request: URLRequest, _ endpoint: TideCoverEndpoint) async throws -> Data {
        let item = Flight(endpoint)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { item.start(request, completion: $0) }
        }, onCancel: { item.cancel() })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let item = flight(task) else { completionHandler(nil); return }
        item.redirects += 1
        completionHandler(item.redirects <= 3 ? item.endpoint.redirect(request.url) : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let item = flight(dataTask) else { completionHandler(.cancel); return }
        item.failure = item.endpoint.responseError(response)
        completionHandler(item.failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let item = flight(dataTask), item.failure == nil else { return }
        guard data.count <= item.endpoint.limit - item.body.count else {
            item.failure = LookupFailure.oversized
            dataTask.cancel()
            return
        }
        item.body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        flight(task, finished: true)?.finish(error)
    }
}
