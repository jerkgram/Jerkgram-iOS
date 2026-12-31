import Foundation

/// Only settings that explicitly opt in use this namespace. Account identifiers,
/// peer lists, authorizations and account-owned data never follow the switch.
public enum JerkgramSettingsProfile {
    public enum Group: String {
        case mode, options, appearance, balances, tabs, ghost, retention, winter
    }

    // Share only the two switches, never the owner's status, colours, emoji
    // file identifiers, expiration, or the backing Postbox preference.
    public struct Appearance: Equatable {
        public let emoji: Bool
        public let colors: Bool
        public static let key = "setting.jerkgram.LocalPremium.Switches.v1"

        public init(emoji: Bool, colors: Bool) {
            self.emoji = emoji
            self.colors = colors
        }

        public var stored: [Bool] { [self.emoji, self.colors] }

        static func read(_ prefix: String, defaults: UserDefaults = .standard) -> Self? {
            guard let flags = defaults.object(forKey: prefix + key) as? [NSNumber], flags.count == 2,
                  flags.allSatisfy({ String(cString: $0.objCType) == String(cString: NSNumber(value: true).objCType) }) else { return nil }
            return Self(emoji: flags[0].boolValue, colors: flags[1].boolValue)
        }

        func replace(_ prior: Self, prefix: String, defaults: UserDefaults = .standard) -> Bool {
            precondition(Thread.isMainThread)
            guard !switching, activePrefix(defaults: defaults) == prefix,
                  Self.read(prefix, defaults: defaults) == prior else { return false }
            defaults.set(self.stored, forKey: prefix + Self.key)
            guard activePrefix(defaults: defaults) == prefix, Self.read(prefix, defaults: defaults) == self else { return false }
            didChange(defaults: defaults, group: .appearance)
            return true
        }
    }

    private static let key = "jerkgram.settings.shared.active.v1"
    private static let sweepKey = "jerkgram.settings.shared.sweep.v1"
    private static let namespace = "jerkgram.shared.v1."
    private static let event = Notification.Name("JerkgramSettingsProfile.changed.v1")
    private static var switching = false // main queue, including notification delivery

    public static func activePrefix(defaults: UserDefaults = .standard) -> String? {
        guard let id = defaults.object(forKey: key) as? String, id.utf8.count == 36,
              UUID(uuidString: id)?.uuidString == id else { return nil }
        return namespace + id + "."
    }

    public static func sharedPrefix(accountId: Int64, defaults: UserDefaults = .standard) -> String? {
        return accountId > 0 ? activePrefix(defaults: defaults) : nil
    }

    public static func prefix(accountId: Int64, defaults: UserDefaults = .standard) -> String {
        if let shared = sharedPrefix(accountId: accountId, defaults: defaults) {
            return shared + "setting."
        }
        return "jerkgram.account.\(accountId).setting."
    }

    public final class Observation {
        fileprivate let token: NSObjectProtocol
        fileprivate init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(self.token) }
    }

    /// Settings publishers are main-queue bound. A mode change invalidates every
    /// consumer, while an edit invalidates only the matching group.
    public static func observe(_ group: Group, defaults: UserDefaults = .standard, _ action: @escaping () -> Void) -> Observation {
        return Observation(NotificationCenter.default.addObserver(forName: event, object: defaults, queue: nil) { note in
            guard let raw = note.userInfo?["group"] as? String, raw == Group.mode.rawValue || raw == group.rawValue else { return }
            action()
        })
    }

    public static func didChange(defaults: UserDefaults, group: Group = .retention) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { didChange(defaults: defaults, group: group) }
            return
        }
        guard group == .mode || activePrefix(defaults: defaults) != nil else { return }
        NotificationCenter.default.post(name: event, object: defaults, userInfo: ["group": group.rawValue])
    }

    /// Each activation gets a fresh generation. Interrupted preparation cannot
    /// expose a partial profile or revive a previous account's cleanup grants.
    /// A nil seed restores the untouched personal settings.
    @discardableResult
    public static func replace(accountId: Int64, expectedPrefix: String?, seed: [String: Any]?, defaults: UserDefaults = .standard) -> Bool {
        precondition(Thread.isMainThread)
        guard accountId > 0, !switching, expectedPrefix == activePrefix(defaults: defaults) else { return false }
        switching = true
        defer { switching = false }
        if let seed {
            guard expectedPrefix == nil, defaults.object(forKey: key) == nil,
                  seed["retention"] is Data, seed["tabs"] is [String], seed["winter.owner"] is String,
                  seed.keys.allSatisfy({ $0.hasPrefix("setting.jerkgram.") || ["retention", "tabs", "winter.owner"].contains($0) }),
                  PropertyListSerialization.propertyList(seed, isValidFor: .binary) else { return false }
            let id = UUID().uuidString
            let destination = namespace + id + "."
            guard beginSweep(defaults) else { return false }
            defer { resumeCleanup(defaults: defaults) }
            for (field, value) in seed {
                defaults.set(value, forKey: destination + field)
            }
            guard seed.allSatisfy({ field, value in
                (defaults.object(forKey: destination + field) as? NSObject)?.isEqual(value) == true
            }), defaults.object(forKey: key) == nil else {
                for field in seed.keys { defaults.removeObject(forKey: destination + field) }
                return false
            }
            defaults.set(id, forKey: key)
            guard activePrefix(defaults: defaults) == destination else {
                if defaults.string(forKey: key) != id {
                    for field in seed.keys { defaults.removeObject(forKey: destination + field) }
                }
                return false
            }
        } else {
            guard expectedPrefix != nil, beginSweep(defaults) else { return false }
            defer { resumeCleanup(defaults: defaults) }
            defaults.removeObject(forKey: key)
            guard defaults.object(forKey: key) == nil else { return false }
        }
        didChange(defaults: defaults, group: .mode)
        return true
    }

    // Record one bounded ticket before touching a generation. Replacing it
    // also invalidates any older scan that observed a partially written seed.
    private static func beginSweep(_ defaults: UserDefaults) -> Bool {
        let ticket = UUID().uuidString
        defaults.set(ticket, forKey: sweepKey)
        return defaults.string(forKey: sweepKey) == ticket
    }

    public static func resumeCleanup(defaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        guard let ticket = defaults.object(forKey: sweepKey) as? String, ticket.utf8.count == 36,
              UUID(uuidString: ticket)?.uuidString == ticket else { return }
        Retirement.shared.enqueue(ticket, defaults: defaults)
    }

    // One utility worker per defaults domain. Never enumerate peer lists or
    // unrelated settings on the UI thread. The active UUID is never reused.
    private final class Retirement: @unchecked Sendable {
        static let shared = Retirement()
        private let lock = NSLock()
        private var pending: [ObjectIdentifier: (defaults: UserDefaults, ticket: String?)] = [:]

        func enqueue(_ ticket: String, defaults: UserDefaults) {
            let id = ObjectIdentifier(defaults)
            self.lock.lock()
            let start = self.pending[id] == nil
            self.pending[id] = (defaults, ticket)
            self.lock.unlock()
            guard start else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6) {
                while true {
                    self.lock.lock()
                    guard let job = self.pending[id], let ticket = job.ticket else {
                        self.pending.removeValue(forKey: id)
                        self.lock.unlock()
                        return
                    }
                    self.pending[id]?.ticket = nil
                    self.lock.unlock()
                    self.sweep(job.defaults, ticket: ticket)
                }
            }
        }

        private func sweep(_ defaults: UserDefaults, ticket: String) {
            let keys = defaults.dictionaryRepresentation().keys
            let active = activePrefix(defaults: defaults)
            guard active != nil || defaults.object(forKey: key) == nil,
                  defaults.string(forKey: sweepKey) == ticket else { return }
            for field in keys where field.hasPrefix(namespace) {
                let part = field.dropFirst(namespace.count)
                let id = String(part.prefix(36))
                guard UUID(uuidString: id)?.uuidString == id, part.dropFirst(36).first == ".",
                      namespace + id + "." != active else { continue }
                let suffix = part.dropFirst(37)
                guard Self.known(suffix) else { continue }
                defaults.removeObject(forKey: field)
                if defaults.object(forKey: field) != nil { return }
            }
            DispatchQueue.main.async { [weak defaults] in
                if let defaults, defaults.string(forKey: sweepKey) == ticket {
                    defaults.removeObject(forKey: sweepKey)
                }
            }
        }

        private static func known(_ field: Substring) -> Bool {
            if field == "retention" || field == "tabs" || field == "winter.owner" || field.hasPrefix("setting.jerkgram.") {
                return true
            }
            for prefix in ["jerkgram.retention.maintenance.production.", "jerkgram.retention.media-maintenance.production."] {
                if field.hasPrefix(prefix) {
                    let value = field.dropFirst(prefix.count)
                    return value.utf8.count <= 19 && Int64(value).map { $0 > 0 && String($0) == value } == true
                }
            }
            return false
        }
    }
}
