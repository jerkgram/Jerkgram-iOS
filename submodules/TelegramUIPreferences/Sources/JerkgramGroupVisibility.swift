import Foundation
import SwiftSignalKit
#if canImport(TelegramCore)
import TelegramCore
#endif

public protocol JerkgramGroupVisibilityProviding: AnyObject {
    var jerkgramGroupVisibility: JerkgramGroupVisibility { get }
}

/// Independent presentation choices. Does not read or write the block list.
public final class JerkgramGroupVisibility {
    public struct Selection: Equatable {
        public static let none = Selection(messages: false, reactions: false)
        public let messages: Bool
        public let reactions: Bool
    }

    private let defaults: UserDefaults
    private let accountPeerId: Int64
    private var observation: JerkgramSettingsProfile.Observation?
    private var prefix: String { JerkgramSettingsProfile.prefix(accountId: self.accountPeerId, defaults: self.defaults) + "jerkgram.Messages." }
    private let published: ValuePromise<Selection>
    public private(set) var current: Selection
    public var changes: Signal<Selection, NoError> { self.published.get() }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.accountPeerId = accountPeerId
        let initial = Self.read(defaults, JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + "jerkgram.Messages.")
        self.current = initial
        self.published = ValuePromise(initial, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    private static func read(_ defaults: UserDefaults, _ prefix: String) -> Selection {
        return Selection(messages: defaults.object(forKey: prefix + "HideBlockedMessages") as? Bool ?? false,
                         reactions: defaults.object(forKey: prefix + "HideBlockedReactions") as? Bool ?? false)
    }

    public func setMessages(_ enabled: Bool) { self.set("HideBlockedMessages", enabled) }
    public func setReactions(_ enabled: Bool) { self.set("HideBlockedReactions", enabled) }

    private func set(_ key: String, _ enabled: Bool) {
        precondition(Thread.isMainThread)
        // A missing key is eligible for migration. An explicit OFF is not.
        let field = self.prefix + key
        if self.defaults.object(forKey: field) as? Bool != enabled {
            self.defaults.set(enabled, forKey: field)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .appearance)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let actual = Self.read(self.defaults, self.prefix)
        guard actual != self.current else { return }
        self.current = actual
        self.published.set(actual)
    }
}
