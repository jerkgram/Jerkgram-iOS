import Foundation

public final class ItemCacheEntryId: Equatable, Hashable {
    public let collectionId: ItemCacheCollectionId
    public let key: ValueBoxKey
    
    public init(collectionId: ItemCacheCollectionId, key: ValueBoxKey) {
        self.collectionId = collectionId
        self.key = key
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(self.collectionId)
        hasher.combine(self.key)
    }

    public static func ==(lhs: ItemCacheEntryId, rhs: ItemCacheEntryId) -> Bool {
        return lhs.collectionId == rhs.collectionId && lhs.key == rhs.key
    }
}

/// A failed observation cannot authorize a put or a removal.
public enum ItemCacheLookup {
    case failed
    case missing
    case entry(CodableEntry)
}

private enum ItemCacheSection: Int8 {
    case items = 0
    case accessIndexToItemId = 1
    case itemIdToAccessIndex = 2
}

final class ItemCacheTable: Table {
    static func tableSpec(_ id: Int32) -> ValueBoxTable {
        return ValueBoxTable(id: id, keyType: .binary, compactValuesOnCreation: false)
    }
    
    private func itemKey(id: ItemCacheEntryId) -> ValueBoxKey {
        let key = ValueBoxKey(length: 1 + 1 + id.key.length)
        key.setInt8(0, value: ItemCacheSection.items.rawValue)
        key.setInt8(1, value: id.collectionId)
        memcpy(key.memory.advanced(by: 2), id.key.memory, id.key.length)
        return key
    }
    
    private func lowerBound(collectionId: ItemCacheCollectionId) -> ValueBoxKey {
        let key = ValueBoxKey(length: 1 + 1)
        key.setInt8(0, value: ItemCacheSection.items.rawValue)
        key.setInt8(1, value: collectionId)
        return key
    }
    
    private func upperBound(collectionId: ItemCacheCollectionId) -> ValueBoxKey {
        return self.lowerBound(collectionId: collectionId).successor
    }
    
    private func itemIdToAccessIndexKey(id: ItemCacheEntryId) -> ValueBoxKey {
        let key = ValueBoxKey(length: 1 + 1 + id.key.length)
        key.setInt8(0, value: ItemCacheSection.accessIndexToItemId.rawValue)
        key.setInt8(1, value: id.collectionId)
        memcpy(key.memory.advanced(by: 2), id.key.memory, id.key.length)
        return key
    }
    
    private func accessIndexToItemId(collectionId: ItemCacheCollectionId, index: Int32) -> ValueBoxKey {
        let key = ValueBoxKey(length: 1 + 1 + 4)
        key.setInt8(0, value: ItemCacheSection.accessIndexToItemId.rawValue)
        key.setInt8(1, value: collectionId)
        key.setInt32(2, value: index)
        return key
    }

    func put(id: ItemCacheEntryId, entry: CodableEntry, metaTable: ItemCacheMetaTable) {
        self.valueBox.set(self.table, key: self.itemKey(id: id), value: ReadBuffer(data: entry.data))
    }

    func retrieve(id: ItemCacheEntryId, metaTable: ItemCacheMetaTable) -> CodableEntry? {
        if let value = self.valueBox.get(self.table, key: self.itemKey(id: id)) {
            return CodableEntry(data: value.makeData())
        }
        return nil
    }
    
    /// One page within the current transaction, with exclusive item cursor.
    /// No access-counter mutation, cached value reads or subscriptions.
    func keys(collectionId: ItemCacheCollectionId, after: ValueBoxKey?, limit: Int) -> [ValueBoxKey] {
        let count = min(128, limit)
        guard count > 0 else { return [] }
        let prefix = self.lowerBound(collectionId: collectionId)
        let end = prefix.successor
        let cursor = after.map { self.itemKey(id: ItemCacheEntryId(collectionId: collectionId, key: $0)) } ?? prefix
        var page: [ValueBoxKey] = []
        page.reserveCapacity(count)
        self.valueBox.range(self.table, start: cursor, end: end, keys: { row in
            let length = row.length - prefix.length
            guard length > 0 else { return true }
            // ValueBox can reuse a statement's storage on the very next step.
            let owned = ValueBoxKey(length: length)
            memcpy(owned.memory, row.memory.advanced(by: prefix.length), length)
            page.append(owned)
            return page.count < count
        }, limit: count)
        return page
    }

    /// Read the proof together with the key. A checked value range is
    /// ascending, with an exclusive cursor, even when the last item was deleted.
    func reviewPage(collectionId: ItemCacheCollectionId, after: ValueBoxKey?, limit: Int) -> [(ValueBoxKey, CodableEntry)]? {
        guard (1 ... 128).contains(limit) else { return nil }
        let prefix = self.lowerBound(collectionId: collectionId)
        let cursor = after.map { self.itemKey(id: ItemCacheEntryId(collectionId: collectionId, key: $0)) } ?? prefix
        var rows: [(ValueBoxKey, CodableEntry)] = []
        rows.reserveCapacity(limit)
        var valid = true
        self.valueBox.range(self.table, start: cursor, end: prefix.successor, values: { row, value in
            let length = row.length - prefix.length
            guard length > 0 else { valid = false; return false }
            let key = ValueBoxKey(length: length)
            memcpy(key.memory, row.memory.advanced(by: prefix.length), length)
            rows.append((key, CodableEntry(data: value.makeData())))
            return rows.count < limit
        }, limit: limit)
        return valid ? rows : nil
    }

    func remove(id: ItemCacheEntryId, metaTable: ItemCacheMetaTable) {
        self.valueBox.remove(self.table, key: self.itemKey(id: id), secure: false)
    }
    
    func removeAll(collectionId: ItemCacheCollectionId) {
        self.valueBox.removeRange(self.table, start: self.lowerBound(collectionId: collectionId), end: self.upperBound(collectionId: collectionId))
    }
    
    override func clearMemoryCache() {
        
    }
    
    override func beforeCommit() {
        
    }
}
