import Foundation
import CoreFoundation
import CryptoKit
import SwiftSignalKit

/// One device choice for every About screen and the application collector.
/// A missing key stays closed until startup has classified the installation.
public final class JerkgramUsagePreference {
    public static let shared = JerkgramUsagePreference(defaults: .standard)
    private static let key = "jerkgram.telemetry.anonymous.enabled"
    private static let revokedKey = "jerkgram.analytics.v3.revoked"
    private let defaults: UserDefaults
    private let value: ValuePromise<Bool>
    private let mutation = NSLock()
    private var retiredQueues: [String] = []
    private var willDisable: (() -> Void)?
    private var changed: ((Bool) -> Void)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.value = ValuePromise(Self.flag(defaults.object(forKey: Self.key)) == true, ignoreRepeated: true)
    }

    // UserDefaults.bool(forKey:) accepts strings and arbitrary nonzero numbers.
    private static func flag(_ raw: Any?) -> Bool? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    public var current: Bool { Self.flag(self.defaults.object(forKey: Self.key)) == true }
    public var revoked: Bool {
        guard let marker = self.defaults.object(forKey: Self.revokedKey) else { return false }
        return Self.flag(marker) != false
    }

    // The device preferences accepted two historical aliases in any ASCII
    // case. Recognize only the first component of a real domain key. These
    // SHA-256 identifiers are for the lowercased aliases without the dot.
    private static let formerNamespace: [UInt8] = [
        0xba, 0x9b, 0x1c, 0x94, 0x7a, 0x8f, 0xb0, 0xe1, 0xb1, 0xd3, 0x8f, 0x7c, 0x79, 0x6c, 0xf5, 0x87,
        0x69, 0xc9, 0x2d, 0xf2, 0x4c, 0xe1, 0x6d, 0x80, 0x57, 0x6a, 0xc2, 0x4a, 0x3b, 0xd1, 0x69, 0xb7
    ]
    private static let formerShortNamespace: [UInt8] = [
        0x0b, 0x40, 0x72, 0x81, 0x76, 0x8f, 0x0e, 0x83, 0x3a, 0xfe, 0xf4, 0x7e, 0xd4, 0x64, 0xb6, 0x57,
        0x1d, 0x01, 0xca, 0x4d, 0x53, 0xc1, 0x2c, 0xe5, 0xc5, 0x1d, 0x14, 0x62, 0xf4, 0xad, 0x66, 0x77
    ]

    public static func settingName(for key: String) -> Substring? {
        guard let dot = key.prefix(10).firstIndex(of: ".") else { return nil }
        let prefix = key[..<dot]
        guard prefix.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let folded = prefix.lowercased()
        if folded != "jerkgram" {
            let count = folded.utf8.count
            guard count == 2 || count == 9,
                  SHA256.hash(data: Data(folded.utf8)).elementsEqual(count == 2 ? formerShortNamespace : formerNamespace) else { return nil }
        }
        return key[key.index(after: dot)...]
    }

    /// Called once, on the analytics utility queue. Winter migrated entire
    /// defaults domains. Here only the previous statistics keys are read.
    /// Canonical choices supersede stale aliases left by that migration.
    public func resolveInitialChoice(domainName: String?, freshInstall: Bool, priorReceipt: Bool) -> (enabled: Bool, firstLaunch: Bool)? {
        guard let domainName else { return nil }
        let domain = self.defaults.persistentDomain(forName: domainName) ?? [:]
        var choices: [Bool] = []
        var legacyRevoked = false
        var legacyEvidence = false
        var retiredQueues: [String] = []
        let retired: Set<String> = ["telemetry.secret.v1", "telemetry.firstdate.v1",
            "telemetry.installreceipt.v1", "telemetry.installreported.v1", "telemetry.lastsuccess.v1",
            "telemetry.lastattempt.v2", "telemetry.opens.count", "telemetry.opens.day"]
        for (key, value) in domain {
            guard let name = Self.settingName(for: key)?.lowercased() else { continue }
            switch name {
            case "telemetry.anonymous.enabled":
                choices.append(Self.flag(value) == true)
            case "analytics.v3.revoked":
                legacyRevoked = legacyRevoked || Self.flag(value) != false
            case "runtime.namespacemigration.v1":
                legacyEvidence = true
            case "analytics.v3.state":
                legacyEvidence = true
                // The canonical blob is owned by atomic file migration.
                // Never combine it with retired duplicate queues.
                if key != "jerkgram.analytics.v3.state" { retiredQueues.append(key) }
            default:
                if name.hasPrefix("telemetry.") { legacyEvidence = true }
                if retired.contains(name) { self.defaults.removeObject(forKey: key) }
            }
        }
        // A foreground toggle may have happened while the domain was read.
        // Never hold the lock during domain enumeration, disk flushes, gate
        // cancellation or callbacks to Settings.
        self.mutation.lock()
        defer { self.mutation.unlock() }
        self.retiredQueues = retiredQueues
        let marker = self.defaults.object(forKey: Self.revokedKey)
        if marker == nil && legacyRevoked { self.defaults.set(true, forKey: Self.revokedKey) }
        if let canonical = self.defaults.object(forKey: Self.key) {
            guard let enabled = Self.flag(canonical) else { return nil }
            // A malformed marker must never enable a collector. An explicit
            // OFF must still reach the cleanup path in that case.
            if enabled && marker != nil && Self.flag(marker) == nil { return nil }
            return (enabled, false)
        }
        let enabled: Bool
        if self.revoked {
            enabled = false
        } else if !choices.isEmpty {
            enabled = !choices.contains(false)
        } else if priorReceipt || (freshInstall && !legacyEvidence && marker == nil) {
            enabled = true
        } else {
            // Pre-analytics Foundation displayed OFF with no key. There is
            // no permission to infer ON from an existing or unknown install.
            return nil
        }
        self.defaults.set(enabled, forKey: Self.key)
        guard Self.flag(self.defaults.object(forKey: Self.key)) == enabled else { return nil }
        return (enabled, enabled && freshInstall && choices.isEmpty && !priorReceipt)
    }

    /// Clear the marker only after an empty queue/new identity is durable.
    /// A later OFF wins over a utility write from an earlier ON.
    public func persistRevocation(_ revoked: Bool) -> Bool {
        self.mutation.lock()
        if !revoked && !self.current {
            self.mutation.unlock()
            return false
        }
        let retire = revoked || self.revoked ? self.retiredQueues : []
        self.defaults.set(revoked, forKey: Self.revokedKey)
        self.mutation.unlock()
        for key in retire { self.defaults.removeObject(forKey: key) }
        if self.defaults.synchronize() && Self.flag(self.defaults.object(forKey: Self.revokedKey)) == revoked {
            return true
        }
        if !revoked {
            self.defaults.set(true, forKey: Self.revokedKey)
            _ = self.defaults.synchronize()
        }
        return false
    }

    public func bind(willDisable: @escaping () -> Void, changed: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        self.willDisable = willDisable
        self.changed = changed
    }

    public func refresh() {
        precondition(Thread.isMainThread)
        self.value.set(self.current)
    }

    var changes: Signal<Bool, NoError> {
        // Read back before the first row is constructed, including when a
        // different About page has just revoked a previously stored choice.
        self.refresh()
        return self.value.get()
    }

    func set(_ enabled: Bool) {
        precondition(Thread.isMainThread)
        if !enabled { self.willDisable?() }
        self.mutation.lock()
        let previous = Self.flag(self.defaults.object(forKey: Self.key))
        if enabled && previous != true {
            // Includes manual enable from unknown storage. Never revive
            // an older queue while an OFF cleanup is still pending.
            self.defaults.set(true, forKey: Self.revokedKey)
        }
        if previous != enabled {
            self.defaults.set(enabled, forKey: Self.key)
        }
        if !enabled { self.defaults.set(true, forKey: Self.revokedKey) }
        let effective = enabled && self.current
        self.mutation.unlock()
        if !effective || previous != effective { self.changed?(effective) }
        self.refresh()
    }
}
