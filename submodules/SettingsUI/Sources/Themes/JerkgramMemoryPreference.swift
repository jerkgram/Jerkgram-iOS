import Foundation
import SwiftSignalKit

public protocol JerkgramMemoryProviding: AnyObject {
    var jerkgramMemory: JerkgramMemoryPreference { get }
}

/// The footprint is process-wide. The choice to show it belongs to the account.
public final class JerkgramMemoryPreference {
    private static let unavailable = JerkgramMemoryPreference()
    private let defaults: UserDefaults?
    private let key: String
    private let enabled: ValuePromise<Bool>

    public static func forContext(_ context: AnyObject) -> JerkgramMemoryPreference {
        return (context as? JerkgramMemoryProviding)?.jerkgramMemory ?? self.unavailable
    }

    private init() {
        self.defaults = nil
        self.key = ""
        self.enabled = ValuePromise(false, ignoreRepeated: true)
    }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        let key = "jerkgram.account.\(accountPeerId).setting.jerkgram.Appearance.ShowRamUnderClock"
        self.defaults = defaults
        self.key = key
        self.enabled = ValuePromise(defaults.object(forKey: key) as? Bool ?? false, ignoreRepeated: true)
    }

    var current: Bool { self.defaults?.object(forKey: self.key) as? Bool ?? false }

    public var changes: Signal<Bool, NoError> {
        return self.enabled.get()
    }

    func setEnabled(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard let defaults = self.defaults else { return }
        if defaults.object(forKey: self.key) as? Bool != value {
            defaults.set(value, forKey: self.key)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        guard self.defaults != nil else { return }
        self.enabled.set(self.current)
    }
}
