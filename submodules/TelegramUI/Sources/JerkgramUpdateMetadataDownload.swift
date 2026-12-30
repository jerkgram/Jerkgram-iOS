import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum JerkgramUpdateMetadata {
    static func allows(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        if let port = components.port, !(1 ... 65535).contains(port) { return false }
        return true
    }

    static func releaseNotes(data: Data, current: Int) -> URL? {
        guard data.count <= JerkgramUpdateMetadataBuffer.maximumBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String, let build = Int(version), build > current,
              let path = json["url"] as? String, let notes = URL(string: path), allows(notes) else {
            return nil
        }
        return notes
    }
}

/// The update response is metadata, never an installer. Bound it while it
/// arrives rather than downloading/decoding an arbitrary-size file.
struct JerkgramUpdateMetadataBuffer {
    static let maximumBytes = 1024 * 1024
    private(set) var bytes = Data()
    private(set) var acceptedResponse = false
    private(set) var failed = false

    mutating func accept(status: Int, url: URL?, expectedBytes: Int64) -> Bool {
        guard !failed, !acceptedResponse, (200 ..< 300).contains(status), let url,
              JerkgramUpdateMetadata.allows(url), expectedBytes <= Int64(Self.maximumBytes) else {
            failed = true
            return false
        }
        acceptedResponse = true
        return true
    }

    mutating func append(_ data: Data) -> Bool {
        guard acceptedResponse, !failed, data.count <= Self.maximumBytes - bytes.count else {
            failed = true
            bytes.removeAll(keepingCapacity: false)
            return false
        }
        bytes.append(data)
        return true
    }

    var result: Data? { acceptedResponse && !failed ? bytes : nil }
}

final class JerkgramUpdateMetadataDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var started = false
    private var completion: ((Data?) -> Void)?
    private var buffer = JerkgramUpdateMetadataBuffer()
    private var session: URLSession?

    init(url: URL, completion: @escaping (Data?) -> Void) {
        self.url = url
        self.completion = completion
        super.init()
    }

    func start() {
        lock.lock()
        guard !started, completion != nil else { lock.unlock(); return }
        started = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            lock.lock()
            let active = completion != nil
            lock.unlock()
            guard active else { return }
            guard JerkgramUpdateMetadata.allows(url) else { finish(nil); return }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            #if os(iOS)
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            #endif
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .utility
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            let task = session.dataTask(with: request)
            lock.lock()
            guard completion != nil, self.session == nil else { lock.unlock(); session.invalidateAndCancel(); return }
            self.session = session
            task.resume()
            lock.unlock()
        }
    }

    func cancel() {
        lock.lock()
        completion = nil
        let current = session
        session = nil
        buffer = JerkgramUpdateMetadataBuffer()
        lock.unlock()
        current?.invalidateAndCancel()
    }

    private func finish(_ data: Data?) {
        lock.lock()
        let callback = completion
        completion = nil
        let current = session
        session = nil
        buffer = JerkgramUpdateMetadataBuffer()
        lock.unlock()
        current?.finishTasksAndInvalidate()
        callback?(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // HTTPS CDN redirects are legitimate for public metadata. Cookies and
        // credential storage are disabled; no private payload is sent by GET.
        guard let next = request.url, JerkgramUpdateMetadata.allows(next), request.httpMethod == "GET" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let allowed = completion != nil && (response as? HTTPURLResponse).map {
            buffer.accept(status: $0.statusCode, url: $0.url, expectedBytes: $0.expectedContentLength)
        } == true
        lock.unlock()
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let allowed = completion != nil && buffer.append(data)
        lock.unlock()
        if !allowed { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let data = error == nil ? buffer.result : nil
        lock.unlock()
        finish(data)
    }
}
