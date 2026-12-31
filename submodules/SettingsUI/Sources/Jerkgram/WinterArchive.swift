import Foundation

extension WinterSettings {
    // All reads participating in a transfer follow pending writes. The queue
    // never waits on the main thread. A cold read need not instantiate the UI.
    static let persistence = DispatchQueue(label: "Jerkgram.WinterPreferences", qos: .utility)

    // Called by the profile's preparation queue, after any pending personal writes.
    static func sharedOwnerSeed(record: Int64, defaults: UserDefaults) -> String? {
        return persistence.sync {
            let stored = self.load(from: defaults)
            guard stored.original == nil else { return nil }
            return stored.value.personalOwnerValue(record: record)
        }
    }

    // Set iteration order is process-dependent. The receipt must survive a
    // restart, and must never contain a different account's local assignments.
    func archiveBytes(record: Int64) throws -> Data {
        let value = self.portable(account: record)
        let data = try JSONEncoder().encode(value)
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        fields["areas"] = value.areas.map(\.rawValue).sorted()
        return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func captured(record: Int64, defaults: UserDefaults) -> Data? {
        let stored = self.load(from: defaults)
        guard stored.original == nil else { return nil }
        return try? stored.value.archiveBytes(record: record)
    }

    static func merging(_ data: Data, record: Int64, defaults: UserDefaults) -> Self? {
        let stored = self.load(from: defaults)
        guard stored.original == nil, let incoming = try? Self.decodePortable(data) else { return nil }
        var result = stored.value
        result.apply(.importAccount(record, incoming))
        return result
    }
}
