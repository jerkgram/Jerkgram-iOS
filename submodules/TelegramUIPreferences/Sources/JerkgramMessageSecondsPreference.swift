import Foundation
import SwiftSignalKit
#if canImport(TelegramCore)
import TelegramCore
#endif

/// Only the UI account implements this. No process-wide active account or
/// per-peer registry is consulted by background message layout.
public protocol JerkgramMessageSecondsProviding: AnyObject {
    var jerkgramMessageSeconds: JerkgramMessageSecondsPreference { get }
}

public final class JerkgramMessageSecondsPreference {
    private static let unavailable = JerkgramMessageSecondsPreference()
    private let defaults: UserDefaults?
    private let accountPeerId: Int64
    private var observation: JerkgramSettingsProfile.Observation?
    private func key(_ defaults: UserDefaults) -> String {
        return JerkgramSettingsProfile.prefix(accountId: self.accountPeerId, defaults: defaults) + "jerkgram.Appearance.MessageSeconds"
    }
    private let value: Atomic<Bool>
    private let published: ValuePromise<Bool>

    public static func forContext(_ context: AnyObject) -> JerkgramMessageSecondsPreference {
        return (context as? JerkgramMessageSecondsProviding)?.jerkgramMessageSeconds ?? self.unavailable
    }

    private init() {
        self.defaults = nil
        self.accountPeerId = 0
        self.value = Atomic(value: false)
        self.published = ValuePromise(false, ignoreRepeated: true)
    }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        let key = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + "jerkgram.Appearance.MessageSeconds"
        let initialValue = defaults.object(forKey: key) as? Bool ?? false
        self.defaults = defaults
        self.accountPeerId = accountPeerId
        self.value = Atomic(value: initialValue)
        self.published = ValuePromise(initialValue, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    public var current: Bool {
        return self.value.with { $0 }
    }

    public var changes: Signal<Bool, NoError> {
        return self.published.get()
    }

    public func setEnabled(_ enabled: Bool) {
        precondition(Thread.isMainThread)
        guard let defaults = self.defaults else { return }
        // Persist an explicit OFF even when the effective default is already off.
        let key = self.key(defaults)
        if defaults.object(forKey: key) as? Bool != enabled {
            defaults.set(enabled, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: defaults, group: .appearance)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        guard let defaults = self.defaults else { return }
        let enabled = defaults.object(forKey: self.key(defaults)) as? Bool ?? false
        if self.value.swap(enabled) != enabled {
            self.published.set(enabled)
        }
    }
}
