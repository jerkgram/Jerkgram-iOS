import Foundation
import SwiftSignalKit
#if canImport(TelegramCore)
import TelegramCore
#endif

public protocol JerkgramMemoryProviding: AnyObject {
    var jerkgramMemory: JerkgramMemoryPreference { get }
}

/// The footprint is process-wide. The choice to show it belongs to the account.
public final class JerkgramMemoryPreference {
    private static let unavailable = JerkgramMemoryPreference()
    private let defaults: UserDefaults?
    private let accountPeerId: Int64
    private var observation: JerkgramSettingsProfile.Observation?
    private func key(_ defaults: UserDefaults) -> String {
        return JerkgramSettingsProfile.prefix(accountId: self.accountPeerId, defaults: defaults) + "jerkgram.Appearance.ShowRamUnderClock"
    }
    private let enabled: ValuePromise<Bool>

    public static func forContext(_ context: AnyObject) -> JerkgramMemoryPreference {
        return (context as? JerkgramMemoryProviding)?.jerkgramMemory ?? self.unavailable
    }

    private init() {
        self.defaults = nil
        self.accountPeerId = 0
        self.enabled = ValuePromise(false, ignoreRepeated: true)
    }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        let key = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + "jerkgram.Appearance.ShowRamUnderClock"
        self.defaults = defaults
        self.accountPeerId = accountPeerId
        self.enabled = ValuePromise(defaults.object(forKey: key) as? Bool ?? false, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    var current: Bool {
        guard let defaults = self.defaults else { return false }
        return defaults.object(forKey: self.key(defaults)) as? Bool ?? false
    }

    public var changes: Signal<Bool, NoError> {
        return self.enabled.get()
    }

    func setEnabled(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard let defaults = self.defaults else { return }
        let key = self.key(defaults)
        if defaults.object(forKey: key) as? Bool != value {
            defaults.set(value, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: defaults, group: .appearance)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        guard self.defaults != nil else { return }
        self.enabled.set(self.current)
    }
}
