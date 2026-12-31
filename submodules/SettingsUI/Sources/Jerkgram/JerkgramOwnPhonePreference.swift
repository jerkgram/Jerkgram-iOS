import Foundation
import SwiftSignalKit
import AccountContext
#if canImport(TelegramCore)
import TelegramCore
#endif

public protocol JerkgramOwnPhoneProviding: AnyObject {
    var jerkgramOwnPhone: JerkgramOwnPhonePreference { get }
}

/// Display only. The profile/editor always retains Telegram's real account data.
/// The account owns the value, not the current theme or the optional background.
public final class JerkgramOwnPhonePreference {
    private let defaults: UserDefaults
    private let accountPeerId: Int64
    private var observation: JerkgramSettingsProfile.Observation?
    private var key: String { JerkgramSettingsProfile.prefix(accountId: self.accountPeerId, defaults: self.defaults) + "jerkgram.Appearance.HideOwnPhone" }
    private let value: ValuePromise<Bool>
    public private(set) var hidden: Bool

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let key = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + "jerkgram.Appearance.HideOwnPhone"
        self.accountPeerId = accountPeerId
        let hidden = defaults.object(forKey: key) as? Bool ?? false
        self.hidden = hidden
        self.value = ValuePromise(hidden, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    public static func preference(_ context: AccountContext) -> JerkgramOwnPhonePreference? {
        return (context as? JerkgramOwnPhoneProviding)?.jerkgramOwnPhone
    }

    public static func isHidden(_ context: AccountContext) -> Bool {
        return preference(context)?.hidden == true
    }

    public static func keepTitle(language: String) -> String {
        return JerkgramSettingsStrings(language: language).russian ? "Оставить текущий номер" : "Keep Current Number"
    }

    var changes: Signal<Bool, NoError> { self.value.get() }

    public func observeChanges(_ changed: @escaping () -> Void) -> Disposable {
        // Initial layout reads hidden directly. Subsequent writes are on main.
        var previous = self.hidden
        return self.changes.startStrict(next: { hidden in
            guard previous != hidden else { return }
            previous = hidden
            changed()
        })
    }

    func setHidden(_ hidden: Bool) {
        precondition(Thread.isMainThread)
        let key = self.key
        if self.defaults.object(forKey: key) as? Bool != hidden {
            self.defaults.set(hidden, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .appearance)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let hidden = self.defaults.object(forKey: self.key) as? Bool ?? false
        guard hidden != self.hidden else { return }
        self.hidden = hidden
        self.value.set(hidden)
    }
}
