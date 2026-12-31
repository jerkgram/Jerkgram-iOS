import Foundation
import CoreFoundation
#if canImport(TelegramCore)
import TelegramCore
#endif

public struct JerkgramLocalBalanceSelection: Equatable {
    public let profile: String
    public var enabled: Bool
    public var amount: String
}

// Keep the two Build203 keys and their exact types. A reader that overlaps a
// write sees the preceding pair, including in synchronous defaults callbacks.
// Never hold the lock across defaults access or notification delivery.
struct JerkgramLocalBalanceStore {
    let enabledKey: String
    let amountKey: String
    let changed: Notification.Name
    let normalize: (String) -> String?

    private struct Key: Hashable {
        let defaults: ObjectIdentifier
        let enabled: String
        let amount: String
    }

    private struct Values: Equatable {
        let enabled: Bool?
        // Keep the original text for export and rollback, and parse it once
        // for the editor and display projections of the same snapshot.
        let amount: String?
        let canonical: String?
    }

    private static let lock = NSLock()
    private static var pending: [Key: Values] = [:]
    private static var revision: UInt64 = 0

    private func key(_ prefix: String, _ defaults: UserDefaults) -> Key {
        Key(defaults: ObjectIdentifier(defaults), enabled: prefix + self.enabledKey, amount: prefix + self.amountKey)
    }

    private static func boolean(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func stored(_ key: Key, _ defaults: UserDefaults, visibleOnly: Bool = false) -> Values? {
        let flag = defaults.object(forKey: key.enabled)
        let enabled = Self.boolean(flag)
        guard flag == nil || enabled != nil, !visibleOnly || enabled == true else { return nil }
        guard let text = defaults.object(forKey: key.amount) else {
            return Values(enabled: enabled, amount: nil, canonical: nil)
        }
        guard let amount = text as? String, let canonical = self.normalize(amount) else { return nil }
        return Values(enabled: enabled, amount: amount, canonical: canonical)
    }

    private func read(_ prefix: String, defaults: UserDefaults, visibleOnly: Bool = false) -> Values? {
        let key = self.key(prefix, defaults)
        while true {
            Self.lock.lock()
            let previous = Self.pending[key]
            let revision = Self.revision
            Self.lock.unlock()
            if let previous { return previous }
            let result = self.stored(key, defaults, visibleOnly: visibleOnly)
            Self.lock.lock()
            let stable = Self.revision == revision
            Self.lock.unlock()
            if stable { return result }
        }
    }

    // Archive and profile preparation read personal fields verbatim. Absent
    // fields must not turn into explicit false or zero in a 203 archive.
    func personalValues(accountPeerId: Int64, defaults: UserDefaults) -> (enabled: Bool?, amount: String?)? {
        guard let values = self.read("jerkgram.account.\(accountPeerId).setting.", defaults: defaults) else { return nil }
        return (values.enabled, values.amount)
    }

    private func selection(_ values: Values?, prefix: String) -> JerkgramLocalBalanceSelection {
        JerkgramLocalBalanceSelection(profile: prefix, enabled: values?.enabled == true, amount: values?.canonical ?? "0")
    }

    private func active(accountPeerId: Int64, defaults: UserDefaults, visibleOnly: Bool = false) -> (String, Values?) {
        while true {
            let prefix = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults)
            let values = self.read(prefix, defaults: defaults, visibleOnly: visibleOnly)
            if prefix == JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) {
                return (prefix, values)
            }
        }
    }

    func selection(accountPeerId: Int64, defaults: UserDefaults) -> JerkgramLocalBalanceSelection {
        let (prefix, values) = self.active(accountPeerId: accountPeerId, defaults: defaults)
        return self.selection(values, prefix: prefix)
    }

    func visibleAmount(accountPeerId: Int64, defaults: UserDefaults) -> String? {
        guard let values = self.active(accountPeerId: accountPeerId, defaults: defaults, visibleOnly: true).1,
              values.enabled == true else { return nil }
        return values.canonical
    }

    private func write(_ target: Values, replacing before: Values, accountPeerId: Int64, prefix: String, defaults: UserDefaults) -> Bool {
        let key = self.key(prefix, defaults)
        Self.lock.lock()
        guard Self.pending[key] == nil else {
            Self.lock.unlock()
            return false
        }
        Self.pending[key] = before
        Self.revision &+= 1
        Self.lock.unlock()
        defer {
            Self.lock.lock()
            Self.pending.removeValue(forKey: key)
            Self.revision &+= 1
            Self.lock.unlock()
        }
        func current() -> Bool {
            JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) == prefix
        }
        guard self.stored(key, defaults) == before, current(),
              let amount = target.amount, let enabled = target.enabled else { return false }
        if target == before { return true }
        // The application defaults domain supports the same single batch
        // used for personal imports. Custom suites need explicit verification.
        var batched = false
        #if canImport(Darwin)
        if defaults === UserDefaults.standard {
            let fields: [String: Any] = [key.enabled: enabled, key.amount: amount]
            CFPreferencesSetMultiple(fields as CFDictionary, nil, kCFPreferencesCurrentApplication,
                kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            batched = true
        }
        #endif
        var wroteFlag = batched
        if !batched {
            if before.amount != amount { defaults.set(amount, forKey: key.amount) }
            if before.enabled != enabled, self.stored(key, defaults) == Values(enabled: before.enabled, amount: amount, canonical: amount), current() {
                defaults.set(enabled, forKey: key.enabled)
                wroteFlag = true
            }
        }
        if wroteFlag || before.enabled == enabled, self.stored(key, defaults) == target, current() { return true }
        // An observer may have replaced or revoked one field. Restore only
        // this operation's own writes, without creating previously absent keys.
        if wroteFlag, before.enabled != enabled, Self.boolean(defaults.object(forKey: key.enabled)) == enabled {
            if let old = before.enabled { defaults.set(old, forKey: key.enabled) }
            else { defaults.removeObject(forKey: key.enabled) }
        }
        if before.amount != amount, defaults.object(forKey: key.amount) as? String == amount {
            if let old = before.amount { defaults.set(old, forKey: key.amount) }
            else { defaults.removeObject(forKey: key.amount) }
        }
        return false
    }

    func commit(accountPeerId: Int64, enabled: Bool, amount: String, defaults: UserDefaults, replacing previous: JerkgramLocalBalanceSelection?) -> Bool {
        let prefix = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults)
        guard let amount = self.normalize(amount), let before = self.read(prefix, defaults: defaults) else { return false }
        if let previous, previous != self.selection(before, prefix: prefix) { return false }
        let target = Values(enabled: enabled, amount: amount, canonical: amount)
        guard self.write(target, replacing: before, accountPeerId: accountPeerId, prefix: prefix, defaults: defaults) else { return false }
        if before == target { return true }
        NotificationCenter.default.post(name: self.changed, object: nil, userInfo: ["accountPeerId": NSNumber(value: accountPeerId)])
        if let shared = JerkgramSettingsProfile.sharedPrefix(accountId: accountPeerId, defaults: defaults), prefix == shared + "setting." {
            JerkgramSettingsProfile.didChange(defaults: defaults, group: .balances)
        }
        return true
    }
}

// Uses the existing per-account Settings scope. GRAM overrides never enter WalletContext.
public enum JerkgramLocalGramBalance {
    public static let enabledKey = "jerkgram.Gram.LocalBalance.Enabled"
    public static let amountKey = "jerkgram.Gram.LocalBalance.Amount"
    public static let changed = Notification.Name("JerkgramLocalGramBalanceChanged")
    private static let store = JerkgramLocalBalanceStore(enabledKey: enabledKey, amountKey: amountKey, changed: changed, normalize: savedAmount)

    public static func scopedKey(accountPeerId: Int64, key: String, defaults: UserDefaults = .standard) -> String {
        return JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + key
    }

    // One invalidation per live account, delivered through the same display
    // path as a local settings restore. No wallet or engine state is changed.
    public static func observeSharedPresentation(accountPeerId: Int64, defaults: UserDefaults = .standard) -> JerkgramSettingsProfile.Observation? {
        guard accountPeerId > 0 else { return nil }
        return JerkgramSettingsProfile.observe(.balances, defaults: defaults) {
            NotificationCenter.default.post(name: Notification.Name("JerkgramSettingsDidImport"), object: nil,
                userInfo: ["accountPeerId": NSNumber(value: accountPeerId)])
        }
    }

    public static func sanitize(_ text: String) -> String {
        return text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00a0}", with: "").replacingOccurrences(of: ",", with: ".")
    }

    public static func savedAmount(_ text: String) -> String? {
        guard text.utf8.count <= 64 else { return nil }
        let value = sanitize(text)
        guard !value.isEmpty, value.count <= 20, !value.hasSuffix("."),
            value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0])), whole >= 0 else { return nil }
        let result = String(whole) + (parts.count == 2 ? "." + String(parts[1]) : "")
        guard nanotokens(result) != nil else { return nil }
        return result
    }

    // Exact integer arithmetic: avoid Double rounding and reject native Int64 overflow.
    public static func nanotokens(_ canonical: String) -> Int64? {
        guard !canonical.isEmpty, canonical.count <= 20, !canonical.hasSuffix("."),
              canonical.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return nil }
        let parts = canonical.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = Int64(parts[0]), whole >= 0 else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 9, let fractional = Int64(fraction + String(repeating: "0", count: 9 - fraction.count)) else { return nil }
        let (base, productOverflow) = whole.multipliedReportingOverflow(by: 1_000_000_000)
        let (result, sumOverflow) = base.addingReportingOverflow(fractional)
        return productOverflow || sumOverflow ? nil : result
    }

    public static func enabled(accountPeerId: Int64, defaults: UserDefaults = .standard) -> Bool {
        return selection(accountPeerId: accountPeerId, defaults: defaults).enabled
    }

    public static func amount(accountPeerId: Int64, defaults: UserDefaults = .standard) -> String {
        return selection(accountPeerId: accountPeerId, defaults: defaults).amount
    }

    public static func selection(accountPeerId: Int64, defaults: UserDefaults = .standard) -> JerkgramLocalBalanceSelection {
        return store.selection(accountPeerId: accountPeerId, defaults: defaults)
    }

    public static func personalValues(accountPeerId: Int64, defaults: UserDefaults) -> (enabled: Bool?, amount: String?)? {
        return store.personalValues(accountPeerId: accountPeerId, defaults: defaults)
    }

    public static func visualBalance(accountPeerId: Int64, defaults: UserDefaults = .standard) -> Int64? {
        // An invalid or missing saved value is not a request to display zero.
        return store.visibleAmount(accountPeerId: accountPeerId, defaults: defaults).flatMap(nanotokens)
    }

    @discardableResult
    public static func commit(accountPeerId: Int64, enabled: Bool, amount: String, defaults: UserDefaults = .standard,
                              replacing previous: JerkgramLocalBalanceSelection? = nil) -> Bool {
        return store.commit(accountPeerId: accountPeerId, enabled: enabled, amount: amount, defaults: defaults, replacing: previous)
    }
}
