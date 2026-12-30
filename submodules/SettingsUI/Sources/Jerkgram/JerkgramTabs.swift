import Foundation

/// Uses the account record identifier, not the Telegram user id. The native
/// calls and news switches remain authoritative when either tab is unavailable.
public struct JerkgramTabs: Equatable {
    public enum Option: String, CaseIterable {
        case contacts, hideContacts, hideNews, hideCalls
    }

    public static let changed = Notification.Name("JerkgramTabs.changed")
    private(set) var keys: Set<String>

    static func key(_ account: Int64) -> String { "Jerkgram.tabs.v1.\(account)" }

    public init(account: Int64, defaults: UserDefaults = .standard) {
        self.keys = Set(defaults.stringArray(forKey: Self.key(account)) ?? [])
    }

    init?(portable: [String]) {
        let keys = Set(portable)
        guard keys.count == portable.count, keys.allSatisfy({ Option(rawValue: $0) != nil }),
              !(keys.contains("contacts") && keys.contains("hideContacts")) else { return nil }
        self.keys = keys
    }

    func contains(_ option: Option) -> Bool { self.keys.contains(option.rawValue) }

    mutating func toggle(_ option: Option) {
        if !self.keys.insert(option.rawValue).inserted { self.keys.remove(option.rawValue) }
        switch option {
        case .contacts: self.keys.remove(Option.hideContacts.rawValue)
        case .hideContacts: self.keys.remove(Option.contacts.rawValue)
        case .hideNews, .hideCalls: break
        }
    }

    public func visibility(calls: Bool, news: Bool) -> (contacts: Bool, calls: Bool, news: Bool) {
        let feed = news && !self.contains(.hideNews)
        return (self.contains(.contacts) || (!feed && !self.contains(.hideContacts)),
                calls && !self.contains(.hideCalls), feed)
    }

    func store(account: Int64, defaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        defaults.set(self.keys.sorted(), forKey: Self.key(account))
        NotificationCenter.default.post(name: Self.changed, object: account)
    }
}
