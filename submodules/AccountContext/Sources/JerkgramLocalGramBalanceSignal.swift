import Foundation
import SwiftSignalKit
import TelegramCore

/// Keep origin alongside the amount. An override may be numerically equal to
/// the real balance while still requiring different precision on screen.
public struct JerkgramBalancePresentation<Amount: Equatable>: Equatable {
    public let native: Amount
    public let local: Amount?
    public var displayed: Amount { self.local ?? self.native }

    public init(native: Amount, local: Amount? = nil) {
        self.native = native
        self.local = local
    }
}

extension JerkgramLocalGramBalance {
    public typealias Presentation = JerkgramBalancePresentation<Int64>

    /// A profile may have no public card. Keep its private label separate from
    /// WalletCard / WalletContext and recheck the account at the point of use.
    public struct OwnerBalance: Equatable {
        fileprivate let accountPeerId: Int64
        fileprivate let amount: Int64

        public func value(accountPeerId: Int64, isOwnPeer: Bool) -> Int64? {
            guard isOwnPeer, self.accountPeerId == accountPeerId else { return nil }
            return self.amount
        }
    }

    public static func ownerBalance(accountPeerId: Int64, defaults: UserDefaults = .standard) -> Signal<OwnerBalance?, NoError> {
        return localAmount(accountPeerId: accountPeerId, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId, defaults: defaults).map {
                OwnerBalance(accountPeerId: accountPeerId, amount: $0)
            }
        }
        |> distinctUntilChanged
    }

    public static func presentation(accountPeerId: Int64, native: Signal<Int64, NoError>, defaults: UserDefaults = .standard) -> Signal<Presentation, NoError> {
        return balancePresentation(accountPeerId: accountPeerId, native: native, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId, defaults: defaults)
        }
    }

    // Presentation-only stream. Subscribers retain the original engine state;
    // this scalar never flows into purchase, transfer or revenue authorization.
    public static func displayedBalance(accountPeerId: Int64, native: Signal<Int64, NoError>) -> Signal<Int64, NoError> {
        return displayedAmount(accountPeerId: accountPeerId, native: native, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId)
        }
    }
}

/// Projects only a display amount. Telegram's StarsContext and the wallet
/// keep their real balances for purchases, transfers and eligibility checks.
public enum JerkgramLocalStarsBalance {
    public static let changed = Notification.Name("JerkgramLocalStarsBalanceChanged")
    public static let enabledKey = "jerkgram.Stars.LocalBalance.Enabled"
    public static let amountKey = "jerkgram.Stars.LocalBalance.Amount"
    private static let store = JerkgramLocalBalanceStore(enabledKey: enabledKey, amountKey: amountKey, changed: changed, normalize: savedAmount)

    public static func savedAmount(_ text: String) -> String? {
        guard text.utf8.count <= 64 else { return nil }
        let value = JerkgramLocalGramBalance.sanitize(text)
        guard !value.isEmpty, value.count <= 20, !value.hasSuffix("."),
              value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0])), whole >= 0 else { return nil }
        return String(whole) + (parts.count == 2 ? "." + String(parts[1].prefix(9)) : "")
    }

    public static func selection(accountPeerId: Int64, defaults: UserDefaults = .standard) -> JerkgramLocalBalanceSelection {
        return store.selection(accountPeerId: accountPeerId, defaults: defaults)
    }

    public static func personalValues(accountPeerId: Int64, defaults: UserDefaults) -> (enabled: Bool?, amount: String?)? {
        return store.personalValues(accountPeerId: accountPeerId, defaults: defaults)
    }

    @discardableResult
    public static func commit(accountPeerId: Int64, enabled: Bool, amount: String, defaults: UserDefaults = .standard,
                              replacing previous: JerkgramLocalBalanceSelection? = nil) -> Bool {
        return store.commit(accountPeerId: accountPeerId, enabled: enabled, amount: amount, defaults: defaults, replacing: previous)
    }

    public static func visualBalance(accountPeerId: Int64, defaults: UserDefaults = .standard) -> StarsAmount? {
        guard let canonical = store.visibleAmount(accountPeerId: accountPeerId, defaults: defaults) else { return nil }
        let parts = canonical.split(separator: ".")
        guard let whole = Int64(parts[0]) else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard let nanos = Int32(fraction + String(repeating: "0", count: 9 - fraction.count)) else { return nil }
        return StarsAmount(value: whole, nanos: nanos)
    }

    /// Settings rows and gift labels also need the real amount for Telegram's
    /// availability checks. Keep the two scalars together without retaining a
    /// StarsContext.State or feeding presentation values back to the engine.
    public typealias Presentation = JerkgramBalancePresentation<StarsAmount>

    public static func amounts(accountPeerId: Int64, native: Signal<StarsAmount, NoError>, defaults: UserDefaults = .standard) -> Signal<Presentation, NoError> {
        return balancePresentation(accountPeerId: accountPeerId, native: native, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId, defaults: defaults)
        }
    }

    public static func presentation(accountPeerId: Int64, native: Signal<StarsAmount?, NoError>, defaults: UserDefaults = .standard) -> Signal<Presentation?, NoError> {
        let local = localAmount(accountPeerId: accountPeerId, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId, defaults: defaults)
        }
        return combineLatest(native |> distinctUntilChanged, local)
        |> map { native, local -> Presentation? in
            guard let native else { return nil }
            return Presentation(native: native, local: local)
        }
        |> distinctUntilChanged
    }

    public static func displayedBalance(accountPeerId: Int64, native: Signal<StarsAmount, NoError>) -> Signal<StarsAmount, NoError> {
        return displayedAmount(accountPeerId: accountPeerId, native: native, changed: Self.changed) {
            Self.visualBalance(accountPeerId: accountPeerId)
        }
    }
}

func displayedAmount<Value: Equatable>(accountPeerId: Int64, native: Signal<Value, NoError>, changed: Notification.Name, read: @escaping () -> Value?) -> Signal<Value, NoError> {
    return balancePresentation(accountPeerId: accountPeerId, native: native, changed: changed, read: read)
    |> map { $0.displayed }
    |> distinctUntilChanged
}

private func balancePresentation<Value: Equatable>(accountPeerId: Int64, native: Signal<Value, NoError>, changed: Notification.Name, read: @escaping () -> Value?) -> Signal<JerkgramBalancePresentation<Value>, NoError> {
    let local = localAmount(accountPeerId: accountPeerId, changed: changed, read: read)
    return combineLatest(native |> distinctUntilChanged, local)
    |> map { native, local in JerkgramBalancePresentation(native: native, local: local) }
    |> distinctUntilChanged
}

private func localAmount<Value>(accountPeerId: Int64, changed: Notification.Name, read: @escaping () -> Value?) -> Signal<Value?, NoError> {
    return Signal { subscriber in
        let publish = {
            subscriber.putNext(read())
        }
        let observers = [changed, Notification.Name("JerkgramSettingsDidImport")].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { notification in
                guard (notification.userInfo?["accountPeerId"] as? NSNumber)?.int64Value == accountPeerId else { return }
                publish()
            }
        }
        publish()
        return ActionDisposable {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
