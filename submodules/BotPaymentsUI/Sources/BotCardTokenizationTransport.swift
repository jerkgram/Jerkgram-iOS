import Foundation
import TelegramCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Card data and provider tokens are admitted only to an HTTPS origin. The
/// caller may still choose a provider-supplied HTTPS endpoint; redirects never
/// authorize a different recipient or downgrade the transport.
enum BotCardTokenizationTransport {
    static func allows(_ url: URL) -> Bool { JerkgramHTTPSPolicy.allows(url) }
    static func sameOrigin(_ original: URL, _ proposed: URL) -> Bool { JerkgramHTTPSPolicy.sameOrigin(original, proposed) }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if os(iOS)
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        return URLSession(configuration: configuration, delegate: BotCardTokenizationRedirectPolicy(), delegateQueue: nil)
    }()
}

private final class BotCardTokenizationRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let proposed = request.url,
              BotCardTokenizationTransport.sameOrigin(original, proposed) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
