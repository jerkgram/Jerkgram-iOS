import Foundation
import Postbox

// Build220 kept a small, bounded snapshot of public names because a deleted
// or protected source can outlive the peer row that originally supplied its
// attribution.  Keep the store under Jerkgram's name and scope it to the
// current process; it is only a fallback and never grants copy permission.
private enum JerkgramPublicPeerNameStore {
    private static let valuesKey = "jerkgram.PublicPeerNames.V11T"
    private static let orderKey = "jerkgram.PublicPeerNamesOrder.V11T"
    private static let maximumCount = 256
    private static let lock = NSLock()
    private static var values: [String: String]?
    private static var order: [String] = []

    private static func loadIfNeeded() {
        guard self.values == nil else { return }
        self.values = UserDefaults.standard.dictionary(forKey: self.valuesKey) as? [String: String] ?? [:]
        self.order = UserDefaults.standard.stringArray(forKey: self.orderKey) ?? []
    }

    static func store(peerId: PeerId, firstName: String, lastName: String) {
        let first = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
        guard !name.isEmpty else { return }

        self.lock.lock()
        defer { self.lock.unlock() }
        self.loadIfNeeded()

        let defaults = UserDefaults.standard
        let key = String(peerId.toInt64())
        if self.values?[key] == name && self.order.last == key { return }
        var values = self.values ?? [:]
        var order = self.order
        values[key] = name
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > self.maximumCount {
            let removed = order.removeFirst()
            values.removeValue(forKey: removed)
        }
        if self.values != values { defaults.set(values, forKey: self.valuesKey) }
        if self.order != order { defaults.set(order, forKey: self.orderKey) }
        self.values = values
        self.order = order
    }

    static func name(peerId: PeerId) -> String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.loadIfNeeded()
        return self.values?[String(peerId.toInt64())]
    }
}

func jerkgramStorePublicPeerName(peerId: PeerId, firstName: String, lastName: String) {
    JerkgramPublicPeerNameStore.store(peerId: peerId, firstName: firstName, lastName: lastName)
}

func jerkgramStoredPublicPeerName(peerId: PeerId) -> String? {
    return JerkgramPublicPeerNameStore.name(peerId: peerId)
}
