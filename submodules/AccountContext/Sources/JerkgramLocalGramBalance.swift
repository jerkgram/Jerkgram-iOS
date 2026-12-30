import Foundation

// Uses the existing per-account Settings scope. GRAM overrides never enter WalletContext.
public enum JerkgramLocalGramBalance {
    public static let enabledKey = "jerkgram.Gram.LocalBalance.Enabled"
    public static let amountKey = "jerkgram.Gram.LocalBalance.Amount"
    public static let changed = Notification.Name("JerkgramLocalGramBalanceChanged")

    public static func scopedKey(accountPeerId: Int64, key: String) -> String {
        return "jerkgram.account.\(accountPeerId).setting.\(key)"
    }

    public static func sanitize(_ text: String) -> String {
        return text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00a0}", with: "").replacingOccurrences(of: ",", with: ".")
    }

    public static func savedAmount(_ text: String) -> String? {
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
        return defaults.object(forKey: scopedKey(accountPeerId: accountPeerId, key: enabledKey)) as? Bool == true
    }

    public static func amount(accountPeerId: Int64, defaults: UserDefaults = .standard) -> String {
        return defaults.string(forKey: scopedKey(accountPeerId: accountPeerId, key: amountKey)).flatMap(savedAmount) ?? "0"
    }

    public static func visualBalance(accountPeerId: Int64, defaults: UserDefaults = .standard) -> Int64? {
        // An invalid or missing saved value is not a request to display zero.
        guard enabled(accountPeerId: accountPeerId, defaults: defaults),
              let raw = defaults.object(forKey: scopedKey(accountPeerId: accountPeerId, key: amountKey)) as? String,
              let canonical = savedAmount(raw) else { return nil }
        return nanotokens(canonical)
    }

    public static func commit(accountPeerId: Int64, enabled: Bool, amount: String, defaults: UserDefaults = .standard) {
        guard let amount = savedAmount(amount) else { return }
        defaults.set(enabled, forKey: scopedKey(accountPeerId: accountPeerId, key: enabledKey))
        defaults.set(amount, forKey: scopedKey(accountPeerId: accountPeerId, key: amountKey))
        NotificationCenter.default.post(name: changed, object: nil, userInfo: ["accountPeerId": NSNumber(value: accountPeerId)])
    }
}
