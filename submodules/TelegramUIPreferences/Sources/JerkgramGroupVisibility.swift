import Foundation
import SwiftSignalKit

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
    private let prefix: String
    private let published: ValuePromise<Selection>
    public private(set) var current: Selection
    public var changes: Signal<Selection, NoError> { self.published.get() }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.prefix = "jerkgram.account.\(accountPeerId).setting.jerkgram.Messages."
        let initial = Self.read(defaults, self.prefix)
        self.current = initial
        self.published = ValuePromise(initial, ignoreRepeated: true)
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
        if self.defaults.object(forKey: self.prefix + key) as? Bool != enabled {
            self.defaults.set(enabled, forKey: self.prefix + key)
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
