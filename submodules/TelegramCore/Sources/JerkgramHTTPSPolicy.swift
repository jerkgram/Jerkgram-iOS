import Foundation

/// Shared recipient policy for app-owned Foundation HTTP transports. Passing
/// this check does not replace standard system TLS trust validation.
public enum JerkgramHTTPSPolicy {
    public static func allows(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        if let port = components.port, !(1 ... 65535).contains(port) { return false }
        return true
    }

    public static func sameOrigin(_ original: URL, _ proposed: URL) -> Bool {
        guard allows(original), allows(proposed),
              let a = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: proposed, resolvingAgainstBaseURL: false) else { return false }
        return a.host?.lowercased() == b.host?.lowercased() && (a.port ?? 443) == (b.port ?? 443)
    }
}
