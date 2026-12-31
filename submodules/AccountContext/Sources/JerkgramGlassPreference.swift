import Foundation
import SwiftSignalKit
#if canImport(TelegramCore)
import TelegramCore
#endif

/// Main-thread account preference. Only the editor or an enabled style reads the child keys.
/// A nil style restores the native presentation without resetting the children.
public final class JerkgramGlassPreference {
    public enum Option: String, CaseIterable {
        case avatar = "Avatar"
        case animated = "Animated"
        case tint = "Tint"
        case reduced = "Reduced"
        case settings = "Settings.Translucency"

        fileprivate var key: String {
            return self == .settings ? self.rawValue : "ProfileBlur." + self.rawValue
        }
    }

    public struct Style: Equatable {
        public let avatar: Bool
        public let animated: Bool
        public let tint: Bool
        public let reduced: Bool
    }

    public struct Selection: Equatable {
        public let enabled: Bool
        fileprivate let style: Style
        fileprivate let settings: Bool

        public subscript(_ option: Option) -> Bool {
            switch option {
            case .avatar: return self.style.avatar
            case .animated: return self.style.animated
            case .tint: return self.style.tint
            case .reduced: return self.style.reduced
            case .settings: return self.settings
            }
        }
    }

    private let defaults: UserDefaults
    private let accountPeerId: Int64
    private var observation: JerkgramSettingsProfile.Observation?
    private var prefix: String { JerkgramSettingsProfile.prefix(accountId: self.accountPeerId, defaults: self.defaults) + "jerkgram." }
    private let published: ValuePromise<Selection>
    private var model: Selection
    private var hasLoadedOptions = false
    public var current: Bool { self.model.enabled }
    public var settingsEnabled: Bool { self.model.enabled && self.model.settings }

    public init(accountPeerId: Int64, defaults: UserDefaults = .standard) {
        let prefix = JerkgramSettingsProfile.prefix(accountId: accountPeerId, defaults: defaults) + "jerkgram."
        self.defaults = defaults
        self.accountPeerId = accountPeerId
        let value = Self.read(defaults, prefix: prefix, editing: false)
        self.model = value
        self.published = ValuePromise<Selection>(value, ignoreRepeated: true)
        self.observation = JerkgramSettingsProfile.observe(.appearance, defaults: defaults) { [weak self] in self?.refresh() }
    }

    private static func read(_ defaults: UserDefaults, prefix: String, editing: Bool) -> Selection {
        let enabled = defaults.object(forKey: prefix + "Glass.Enabled") as? Bool == true
        func readOption(_ option: Option) -> Bool {
            return (enabled || editing) && defaults.object(forKey: prefix + option.key) as? Bool == true
        }
        let style = Style(avatar: readOption(.avatar), animated: readOption(.animated), tint: readOption(.tint), reduced: readOption(.reduced))
        return Selection(enabled: enabled, style: style, settings: readOption(.settings))
    }

    // Only the appearance page needs stored child values while master is off.
    // Material consumers must not wake up when these dormant values change.
    private func loadOptions() {
        precondition(Thread.isMainThread)
        if !self.hasLoadedOptions {
            self.hasLoadedOptions = true
            self.refresh()
        }
    }

    public var editingValues: Signal<Selection, NoError> {
        self.loadOptions()
        return self.published.get()
    }

    public var currentSelection: Selection {
        self.loadOptions()
        return self.model
    }

    public var selections: Signal<Selection?, NoError> {
        return self.published.get() |> map { $0.enabled ? $0 : nil } |> distinctUntilChanged
    }

    public var styles: Signal<Style?, NoError> {
        return self.selections |> map { $0?.style } |> distinctUntilChanged
    }

    public var settingsStyles: Signal<Style?, NoError> {
        return self.selections |> map { $0?.settings == true ? $0?.style : nil } |> distinctUntilChanged
    }

    // The playlist uses only the master switch.
    public var changes: Signal<Bool, NoError> {
        return self.selections |> map { $0 != nil } |> distinctUntilChanged
    }

    public func setEnabled(_ value: Bool) {
        precondition(Thread.isMainThread)
        let key = self.prefix + "Glass.Enabled"
        if self.defaults.object(forKey: key) as? Bool != value {
            self.defaults.set(value, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .appearance)
        }
        self.refresh()
    }

    public func set(_ option: Option, enabled: Bool) {
        precondition(Thread.isMainThread)
        self.hasLoadedOptions = true
        let key = self.prefix + option.key
        if self.defaults.object(forKey: key) as? Bool != enabled {
            self.defaults.set(enabled, forKey: key)
            JerkgramSettingsProfile.didChange(defaults: self.defaults, group: .appearance)
        }
        self.refresh()
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        let next = Self.read(self.defaults, prefix: self.prefix, editing: self.hasLoadedOptions)
        guard next != self.model else { return }
        self.model = next
        self.published.set(next)
    }
}
