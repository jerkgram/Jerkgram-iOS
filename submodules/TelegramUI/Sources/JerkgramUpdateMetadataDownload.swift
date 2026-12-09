import Foundation
import TelegramCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The update response is metadata, never an installer. Bound it while it
/// arrives rather than downloading/decoding an arbitrary-size file.
struct JerkgramUpdateMetadataBuffer {
    static let maximumBytes = 1024 * 1024
    private(set) var bytes = Data()
    private(set) var acceptedResponse = false
    private(set) var failed = false

    mutating func accept(status: Int, url: URL?, expectedBytes: Int64) -> Bool {
        guard !failed, !acceptedResponse, (200 ..< 300).contains(status), let url,
              JerkgramHTTPSPolicy.allows(url), expectedBytes <= Int64(Self.maximumBytes) else {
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
    private var completion: ((Data?) -> Void)?
    private var buffer = JerkgramUpdateMetadataBuffer()
    private var session: URLSession?

    init(url: URL, completion: @escaping (Data?) -> Void) {
        self.url = url
        self.completion = completion
        super.init()
    }

    func start() {
        DispatchQueue.global(qos: .utility).async { [self] in
            guard JerkgramHTTPSPolicy.allows(url) else { finish(nil); return }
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
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            let task = session.dataTask(with: request)
            lock.lock()
            guard completion != nil else { lock.unlock(); session.invalidateAndCancel(); return }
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
        guard let next = request.url, JerkgramHTTPSPolicy.allows(next), request.httpMethod == "GET" else {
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
