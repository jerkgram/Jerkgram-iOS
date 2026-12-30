import Foundation
import CryptoKit
import TelegramCore

/// Build203 observer pages are typed logical records. Never attach a database
/// from the picker or recreate its live observers from an archive.
struct DocumentProfileHistory {
    struct Inventory: Codable {
        struct Page: Codable, Equatable {
            let relativePath: String
            let recordCount: Int
            let byteCount: Int64
        }
        let version: Int
        let accountPeerId: Int64
        var pages: [Page]
        var tableCounts: [String: Int]
    }

    typealias Row = JerkgramProfileArchiveRow

    struct Source {
        let read: (_ emit: (Row) throws -> Void) throws -> Void
        func export(_ emit: (Row) throws -> Void) throws { try self.read(emit) }
    }

    private static let tables = Row.tables
    private(set) var hasDatabaseRows = false
    private(set) var lastPageRecordCount = 0
    private static let pageLimit = 4 * 1024 * 1024
    private var pages: [String: Inventory.Page] = [:]
    private var counts = Dictionary(uniqueKeysWithValues: tables.map { ($0, 0) })
    private var metadata = Set<String>()
    private(set) var profiles: JerkgramPortableProfiles
    private(set) var unsupported = false
    var prefix: String { "accounts/\(self.profiles.owner)/observer/" }

    // A database can contain older snapshots too. Check the captured live
    // values independently of which historical branches can be projected.
    private var expectedRecords: [String: Data]
    private let verifyingDatabase: Bool
    init(account: Int64, verifying profiles: JerkgramPortableProfiles? = nil, verifyingDatabase: Bool = false) {
        self.verifyingDatabase = verifyingDatabase
        self.profiles = JerkgramPortableProfiles(owner: account)
        self.expectedRecords = profiles?.records ?? [:]
    }

    mutating func receive(_ path: String, data: Data, cancelled: () -> Bool) throws {
        guard path.hasPrefix(self.prefix), data.count <= Self.pageLimit, !cancelled() else { throw Failure.invalid }
        let name = String(path.dropFirst(self.prefix.count))
        guard self.pages[name] == nil else { throw Failure.invalid }
        guard let rows = jerkgramEditableObservation([Row].self, from: data),
              (1...256).contains(rows.count) else { throw Failure.invalid }
        self.lastPageRecordCount = rows.reduce(0) { $0 + ($1.table == "metadata" ? 0 : 1) }
        self.pages[name] = Inventory.Page(relativePath: name, recordCount: rows.count, byteCount: Int64(data.count))
        for row in rows {
            guard !cancelled(), row.isValid(for: self.profiles.owner), self.counts[row.table] != nil else {
                throw Failure.invalid
            }
            self.counts[row.table, default: 0] += 1
            if row.table == "metadata" {
                guard row.values.count == 2, case let .text(key) = row.values[0], self.metadata.insert(key).inserted,
                      row.values == [.text("schema_version"), .text("2")] ||
                      row.values == [.text("account_peer_id"), .text(String(self.profiles.owner))] else { throw Failure.invalid }
                continue
            }
            if row.table != "legacy_sources" || !row.identity.hasPrefix("foundation:") {
                self.hasDatabaseRows = true
            }
            guard row.table == "legacy_sources" else { continue }
            guard row.values.count == 6, row.legacySourceIdentity == nil,
                  case .integer = row.values[0], case let .integer(peer) = row.values[1],
                  case let .text(key) = row.values[2], case let .text(hash) = row.values[3],
                  case let .bytes(payload) = row.values[4], case .text = row.values[5],
                  hash == Row.legacyFingerprint(payload) else { throw Failure.invalid }
            guard let expected = self.profiles.peer(for: key) else { self.unsupported = true; continue }
            guard expected == peer else { throw Failure.invalid }
            guard let wrapper = try PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any],
                  wrapper.count == 1, let bytes = wrapper["value"] as? Data else { self.unsupported = true; continue }
            if self.verifyingDatabase || row.identity.hasPrefix("foundation:"), self.expectedRecords[key] == bytes {
                self.expectedRecords.removeValue(forKey: key)
            }
            do {
                try self.profiles.admit(key: key, peer: peer, data: bytes)
            } catch JerkgramPortableProfiles.Failure.conflict {
                self.unsupported = true
            } catch JerkgramPortableProfiles.Failure.unrecognized {
                self.unsupported = true
            }
        }
    }

    func matches(_ inventory: Inventory) -> Bool {
        guard self.expectedRecords.isEmpty, inventory.version == 1, inventory.accountPeerId == self.profiles.owner,
              self.metadata.count == 2, self.counts == inventory.tableCounts, self.pages.count == inventory.pages.count else { return false }
        return inventory.pages.enumerated().allSatisfy { index, page in
            page.relativePath == String(format: "page-%06d.json", index) && self.pages[page.relativePath] == page
        }
    }

    enum Failure: Error { case invalid }

    struct Media {
        let bytes: Int64
        let sha256: String
        let modified: Double
    }

    /// Reuse the exact scalar descriptors from the settings exporter.
    /// Additional paths are generated locally, never copied from an input.
    static func expandedManifest(_ base: Data, profiles: JerkgramPortableProfiles, history: DocumentMessageHistory? = nil,
                                 media: [String: Media] = [:], database: Source? = nil, directory: URL,
                                 cancelled: () -> Bool) throws -> Data {
        guard let manifest = try JSONSerialization.jsonObject(with: base) as? [String: Any],
              let date = manifest["createdAtMs"], let accounts = manifest["accounts"] as? [[String: Any]],
              accounts.count == 1, let id = accounts[0]["accountPeerId"] as? NSNumber, id.int64Value == profiles.owner,
              var payloads = accounts[0]["payloads"] as? [[String: Any]], payloads.count == 2 else { throw Failure.invalid }
        var files: [[String: Any]] = try payloads.map { item in
            guard let path = item["relativePath"], let size = item["uncompressedBytes"], let checksum = item["sha256"] else { throw Failure.invalid }
            return ["relativePath": path, "byteCount": size, "sha256": checksum]
        }
        let root = "accounts/\(profiles.owner)/"
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(root + "observer"), withIntermediateDirectories: false,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        func store(_ path: String, data: Data) throws -> String {
            guard !cancelled() else { throw Failure.invalid }
            let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try data.write(to: directory.appendingPathComponent(path), options: [.withoutOverwriting, .completeFileProtection])
            files.append(["relativePath": path, "byteCount": data.count, "sha256": checksum])
            return checksum
        }
        let events = root + "events.json"
        guard history == nil || history?.owner == profiles.owner else { throw Failure.invalid }
        let eventData = history?.encoded ?? Data("[]".utf8)
        let digest = try store(events, data: eventData)
        payloads.append(["component": "canonicalEvents", "relativePath": events,
                         "uncompressedBytes": eventData.count, "recordCount": history?.count ?? 0, "sha256": digest])
        let inventory = try self.encode(profiles, database: database, cancelled: cancelled) { path, bytes in
            _ = try store(path, data: bytes)
        }
        for path in media.keys.sorted() {
            guard !cancelled(), let file = media[path],
                  path.hasPrefix(root + "native-media/") || path.hasPrefix(root + "canonical-media/") else { throw Failure.invalid }
            files.append(["relativePath": path, "byteCount": file.bytes, "sha256": file.sha256, "modifiedAt": file.modified])
        }
        let observer = try JSONSerialization.jsonObject(with: JSONEncoder().encode(inventory))
        let account: [String: Any] = ["accountPeerId": id, "payloads": payloads]
        let expanded: [String: Any] = ["schemaVersion": 3, "createdAtMs": date, "accountPeerId": id, "environment": "production",
                                       "account": account, "files": files, "observer": observer]
        return try JSONSerialization.data(withJSONObject: expanded, options: [.sortedKeys])
    }

    static func encode(_ profiles: JerkgramPortableProfiles, database: Source? = nil, cancelled: () -> Bool,
                       write: (String, Data) throws -> Void) throws -> Inventory {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var inventory = Inventory(version: 1, accountPeerId: profiles.owner, pages: [],
                                  tableCounts: Dictionary(uniqueKeysWithValues: tables.map { ($0, 0) }))
        var buffer = Data([91])
        var count = 0
        func flush() throws {
            guard count > 0 else { return }
            let name = String(format: "page-%06d.json", inventory.pages.count)
            buffer.append(93)
            try write("accounts/\(profiles.owner)/observer/" + name, buffer)
            inventory.pages.append(Inventory.Page(relativePath: name, recordCount: count, byteCount: Int64(buffer.count)))
            buffer = Data([91])
            count = 0
        }
        @discardableResult func add(_ row: Row) throws -> Data {
            let data = try encoder.encode(row)
            guard !cancelled(), data.count <= pageLimit - 2 else { throw Failure.invalid }
            if count == 256 || buffer.count + data.count + 2 > pageLimit { try flush() }
            if count != 0 { buffer.append(44) }
            buffer.append(data)
            count += 1
            inventory.tableCounts[row.table, default: 0] += 1
            return data
        }
        for (key, value) in [("schema_version", "2"), ("account_peer_id", String(profiles.owner))] {
            try add(Row(table: "metadata", identity: "metadata:" + key, values: [.text(key), .text(value)]))
        }
        // Keep stable database identities and their event references. Emit
        // a portable source only if the exact current bytes are still absent.
        var missing = Set(profiles.records.keys)
        func finishSources() throws {
            guard !missing.isEmpty else { return }
            for key in missing.sorted() {
                guard !cancelled(), let bytes = profiles.records[key], let peer = profiles.peer(for: key) else { throw Failure.invalid }
                let payload = try PropertyListSerialization.data(fromPropertyList: ["value": bytes], format: .binary, options: 0)
                let digest = SHA256.hash(data: Data(key.utf8) + Data([0]) + payload)
                let identity = digest.map { String(format: "%02x", $0) }.joined()
                let source = digest.prefix(8).reduce(Int64(0)) { ($0 << 8) | Int64($1) } & Int64.max
                let row = Row(table: "legacy_sources", identity: "foundation:" + identity, values: [
                    .integer(source), .integer(peer), .text(key), .text(Row.legacyFingerprint(payload)),
                    .bytes(payload), .text("legacy-unverified-observation")
                ])
                try add(row)
            }
            missing.removeAll()
        }
        try database?.export { row in
            if row.table != "legacy_sources" && !missing.isEmpty { try finishSources() }
            try add(row)
            if row.table == "legacy_sources", row.values.count == 6, case let .text(key) = row.values[2],
               missing.contains(key), case let .bytes(payload) = row.values[4],
               let wrapper = try PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any],
               wrapper.count == 1, let bytes = wrapper["value"] as? Data, profiles.records[key] == bytes {
                missing.remove(key)
            }
        }
        try finishSources()
        try flush()
        return inventory
    }
}
