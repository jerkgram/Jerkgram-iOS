import Foundation

/// Process-local diagnostic snapshot shared by the core and UI. These are
/// disposable push implementation counters, never user history/preferences.
public struct JerkgramPushProbeSnapshot {
    fileprivate let integers: [String: Int]
    fileprivate let strings: [String: String]
    public func integer(forKey key: String) -> Int { self.integers[key] ?? 0 }
    public func string(forKey key: String) -> String? { self.strings[key] }
}

public enum JerkgramPushProbe {
    private static let lock = NSLock()
    private static let prefix = "jerkgram.V10E.Push."
    private static let baseEvents = [
        "authorizedRegisterForRemoteNotifications", "didFailRegisterDeviceToken", "didReceiveRemoteNotification",
        "didRegisterDeviceToken", "invalidationRegisterForRemoteNotifications", "notificationSettingsRead",
        "pushRegistryBase64Failed", "pushRegistryDecryptFailed", "pushRegistryDecryptedPayload",
        "pushRegistryEncryptedPayload", "pushRegistryEncryptedPayloadNil", "pushRegistryJson",
        "pushRegistryJsonFailed", "pushRegistryKeyId", "pushRegistryKeyIdFailed", "pushRegistryMsgId",
        "pushRegistryNotificationKeyFound", "pushRegistryNotificationKeyMissing", "remoteEncryptedPayload",
        "requestNotificationTokenInvalidation", "requestAuthorizationTrue", "requestAuthorizationFalse",
    ]
    private static let events = Set(baseEvents + ["", "Type1", "Type9"].flatMap { type in
        ["Entry", "Request", "Success", "Invalidated", "Error"].map { "registerDevice" + type + $0 }
    })
    private static let stringKeys: Set<String> = [
        "LastDeviceTokenLength", "LastRegisterFail", "LastUserInfoKeys", "LastAPSKeys",
        "LastPushRegistryKeys", "LastPushRegistryPayloadKeys", "LastAuthorizationStatus",
        "LastRegisterDeviceKind", "LastRegisterDeviceSandbox", "LastRegisterDeviceTokenLength",
        "LastRegisterDeviceType", "LastRegisterDeviceTypeRaw", "LastRegisterDeviceSecretLength",
        "LastRegisterDeviceType1Error", "LastRegisterDeviceType9Error", "LastRegisterDeviceError",
    ]
    private static var integers: [String: Int] = [:]
    private static var strings: [String: String] = [:]
    // Exact finite migration; never enumerate/remove a user preferences domain.
    private static let dropObsoletePersistedDiagnostics: Void = {
        let defaults = UserDefaults.standard
        for key in events.map({ $0 + ".Count" }) + Array(stringKeys) + ["Total", "Last", "LastTime", "LastAmount"] {
            defaults.removeObject(forKey: prefix + key)
        }
    }()

    public static func record(_ name: String, amount: Int = 1) {
        guard amount > 0, events.contains(name) else { return }
        _ = dropObsoletePersistedDiagnostics
        lock.lock(); defer { lock.unlock() }
        func increment(_ key: String) {
            let old = integers[key] ?? 0
            let next = old.addingReportingOverflow(amount)
            integers[key] = next.overflow ? Int.max : next.partialValue
        }
        increment(prefix + name + ".Count")
        increment(prefix + "Total")
        strings[prefix + "Last"] = name
        integers[prefix + "LastAmount"] = amount
        // No persisted timestamp; even the transient debug view only needs
        // process uptime, not a new user activity history.
        integers[prefix + "LastTime"] = Int(ProcessInfo.processInfo.systemUptime)
    }

    public static func set(_ key: String, _ value: String) {
        guard stringKeys.contains(key) else { return }
        _ = dropObsoletePersistedDiagnostics
        let safe: String
        switch key {
        case "LastRegisterDeviceKind":
            safe = ["Type1", "Type9"].contains(value) ? value : "unknown"
        case "LastRegisterDeviceSandbox":
            safe = value == "true" ? "true" : value == "false" ? "false" : "unknown"
        case "LastRegisterDeviceType", "LastRegisterDeviceTypeRaw":
            safe = ["1", "9"].contains(value) ? value : "observed"
        case "LastDeviceTokenLength", "LastRegisterDeviceTokenLength", "LastRegisterDeviceSecretLength":
            // Only length, never credential bytes.
            safe = Int(value).map { $0 >= 0 && $0 <= 16384 ? String($0) : "unknown" } ?? "unknown"
        case "LastRegisterDeviceType1Error", "LastRegisterDeviceType9Error", "LastRegisterDeviceError", "LastRegisterFail":
            safe = value == "none" ? "none" : value == "TOKEN_WAS_INVALIDATED" ? "invalidated" : "error"
        default:
            // Notification key names, arbitrary error/context strings and
            // signing/runtime identity details do not enter the sink.
            safe = "observed"
        }
        lock.lock(); strings[prefix + key] = safe; lock.unlock()
    }

    fileprivate static func setTypeSummary(_ summary: String) {
        _ = dropObsoletePersistedDiagnostics
        lock.lock(); strings[prefix + "LastRegisterDeviceType"] = summary; lock.unlock()
    }

    public static func snapshot() -> JerkgramPushProbeSnapshot {
        _ = dropObsoletePersistedDiagnostics
        lock.lock(); defer { lock.unlock() }
        return JerkgramPushProbeSnapshot(integers: integers, strings: strings)
    }
}

enum GhostBaseV10EPushProbeCore {
    static func record(_ name: String, amount: Int = 1) { JerkgramPushProbe.record(name, amount: amount) }
    static func set(_ key: String, _ value: String) { JerkgramPushProbe.set(key, value) }
    static func count(_ name: String) -> Int {
        return JerkgramPushProbe.snapshot().integer(forKey: "jerkgram.V10E.Push." + name + ".Count")
    }

    static func typeStatus(prefix: String) -> String {
        let request = count(prefix + "Request")
        let success = count(prefix + "Success")
        let invalidated = count(prefix + "Invalidated")
        let error = count(prefix + "Error")

        if success > 0 {
            return "success"
        } else if invalidated > 0 {
            return "invalidated"
        } else if error > 0 {
            return "error"
        } else if request > 0 {
            return "requested"
        } else {
            return "not-seen"
        }
    }

    static func setRegisterDeviceTypeSummary(lastType: Int32, kind: String) {
        let t1Entry = count("registerDeviceType1Entry")
        let t1Request = count("registerDeviceType1Request")
        let t1Success = count("registerDeviceType1Success")
        let t1Invalidated = count("registerDeviceType1Invalidated")
        let t1Error = count("registerDeviceType1Error")

        let t9Entry = count("registerDeviceType9Entry")
        let t9Request = count("registerDeviceType9Request")
        let t9Success = count("registerDeviceType9Success")
        let t9Invalidated = count("registerDeviceType9Invalidated")
        let t9Error = count("registerDeviceType9Error")

        let t1Status = typeStatus(prefix: "registerDeviceType1")
        let t9Status = typeStatus(prefix: "registerDeviceType9")

        let summary = "last=\(lastType)/\(kind); type1=\(t1Status) E/R/S/I/ERR=\(t1Entry)/\(t1Request)/\(t1Success)/\(t1Invalidated)/\(t1Error); type9=\(t9Status) E/R/S/I/ERR=\(t9Entry)/\(t9Request)/\(t9Success)/\(t9Invalidated)/\(t9Error)"
        JerkgramPushProbe.setTypeSummary(summary)
    }

}
