import Foundation
import sqlcipher
#if canImport(Darwin)
import Darwin
#endif

/// Open the existing Build203 observer database only for an authorized
/// operation. The account provides its device key, never the picker.
public final class JerkgramProfileArchiveStore {
    public typealias Row = JerkgramProfileArchiveRow
    private typealias Value = Row.Value
    private typealias Table = Row.Table
    enum Failure: Error { case unavailable, invalid, conflict, interrupted }

    private let owner: Int64
    private let key: Data
    private let directory: URL
    private let instance: UUID
    private let record: Int64
    private let writer = DispatchQueue(label: "org.jerkgram.profile.archive", qos: .utility)

    func scheduleRecovery(_ recover: @escaping () -> Void) {
        self.writer.async { recover() }
    }

    init(base: String, peer: Int64, key: Data, instance: UUID, record: Int64) {
        self.owner = peer
        self.key = key
        self.directory = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("jerkgram-profile-history", isDirectory: true)
        self.instance = instance
        self.record = record
    }

    /// Decides whether a history export needs the observer section. A
    /// permission error must reach the database reader, not hide the store.
    public var needsExport: Bool {
        var info = stat()
        return lstat(self.directory.path, &info) == 0 || errno != ENOENT
    }

    struct Review: Equatable {
        fileprivate struct File: Equatable {
            let device: UInt64
            let inode: UInt64
            let size: Int64
            let seconds: Int64
            let nanos: Int64
        }
        let token: JerkgramLegacyProfileHistoryToken
        fileprivate let files: [String: File]
    }

    /// File identities, also used to fence a separate read-only history probe.
    func review() throws -> Review? {
        guard let token = JerkgramLegacyProfileHistoryLifecycle.shared.token(instance: self.instance, accountPeerId: self.owner),
              token.recordId == self.record, !token.testingEnvironment else { throw Failure.unavailable }
        return try self.review(token)
    }

    // The database survives a clear. Its page size, metadata and list of
    // watched peers do not establish that it still contains history.
    func containsHistory(_ reviewed: Review, allowed: () -> Bool) throws -> Bool {
        guard allowed(), reviewed.token.instance == self.instance,
              JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(reviewed.token),
              try self.review(reviewed.token) == reviewed else { throw Failure.interrupted }
        let url = self.directory.appendingPathComponent("history-v2.sqlite")
        let database = try Connection(path: url.path, key: self.key, create: false, readOnly: true)
        try database.verifyOwner(self.owner)
        let found = try Row.layout.contains { table in
            guard allowed() else { throw Failure.interrupted }
            guard table.name != "metadata", table.name != "watched" else { return false }
            return try database.scalar("SELECT 1 FROM \(table.name) LIMIT 1") != nil
        }
        guard allowed(), JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(reviewed.token),
              try self.review(reviewed.token) == reviewed else { throw Failure.interrupted }
        return found
    }

    private func review(_ token: JerkgramLegacyProfileHistoryToken) throws -> Review? {
        var parent = stat()
        guard lstat(self.directory.path, &parent) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard parent.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid }
        var files = [String: Review.File]()
        for leaf in ["history-v2.sqlite", "history-v2.sqlite-wal", "history-v2.sqlite-shm", "history-v2.sqlite-journal"] {
            var info = stat()
            guard lstat(self.directory.appendingPathComponent(leaf).path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw Failure.unavailable
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.invalid }
            if leaf.hasSuffix("-shm") || (leaf.hasSuffix("-wal") && info.st_size == 0) { continue }
            files[leaf] = .init(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino),
                size: Int64(info.st_size), seconds: Int64(info.st_mtimespec.tv_sec), nanos: Int64(info.st_mtimespec.tv_nsec))
        }
        if files.isEmpty { return nil }
        guard files["history-v2.sqlite"] != nil else { throw Failure.invalid }
        return Review(token: token, files: files)
    }

    /// Reconcile Build203's two durable markers only for an authenticated
    /// database. An ordinary launch without a database does no SQL work.
    struct ClearState {
        let pending: Bool
        let applied: String?
        let review: Review
    }

    func clearState(_ token: JerkgramLegacyProfileHistoryToken) throws -> ClearState? {
        guard token.instance == self.instance, token.accountPeerId == self.owner, token.recordId == self.record,
              !token.testingEnvironment,
              JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token) ||
                JerkgramLegacyProfileHistoryLifecycle.shared.isClearing(token) else { throw Failure.interrupted }
        guard let review = try self.review(token) else { return nil }
        let url = self.directory.appendingPathComponent("history-v2.sqlite")
        // Closing the last writable handle checkpoints a crash WAL. The
        // recovery probe must not invalidate its own file selection.
        let db = try Connection(path: url.path, key: self.key, create: false, readOnly: true)
        try db.verifyOwner(self.owner)
        let pending = try db.metadata("legacy_clear_pending")
        let applied = try db.metadata("legacy_clear_receipt")
        if pending != nil {
            guard pending == .text("1"), try db.metadata("manual_history_clear") == .text("1") else { throw Failure.invalid }
        }
        let id: String?
        switch applied {
        case nil: id = nil
        case let .text(value)? where UUID(uuidString: value) != nil: id = value
        default: throw Failure.invalid
        }
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        func checkSession() throws {
            guard lifecycle.isCurrent(token) || lifecycle.isClearing(token) else { throw Failure.interrupted }
        }
        try checkSession()
        return ClearState(pending: pending != nil, applied: id, review: review)
    }

    func finishClear(_ boundary: JerkgramLegacyProfileHistoryToken, receipt: String, allowed: () -> Bool) throws {
        var applied = false
        try self.transact(create: false, clearing: boundary, allowed: allowed) { db, _ in
            guard try db.metadata("legacy_clear_pending") == .text("1"),
                  try JerkgramProfileClearReceipt.read(boundary) == .init(id: receipt, pending: false) else { throw Failure.invalid }
            try db.command("DELETE FROM metadata WHERE key='legacy_clear_pending'")
            try db.execute("INSERT OR REPLACE INTO metadata VALUES('legacy_clear_receipt',?)", [.text(receipt)])
            guard try db.metadata("legacy_clear_receipt") == .text(receipt) else { throw Failure.unavailable }
            applied = true
        }
        guard applied else { throw Failure.unavailable }
    }

    func clear(_ reviewed: Review, during boundary: JerkgramLegacyProfileHistoryToken, allowed: () -> Bool,
               prepare: () throws -> Void) throws {
        guard allowed(), reviewed.token.instance == boundary.instance, try self.review(reviewed.token) == reviewed else {
            throw Failure.interrupted
        }
        var cleared = false
        try self.transact(create: false, clearing: boundary, compact: true, allowed: allowed) { db, _ in
            guard try self.review(reviewed.token) == reviewed else { throw Failure.interrupted }
            try db.walk("SELECT peer_id,source_key,provenance,CASE WHEN source_key GLOB 'observer-v1:*' THEN payload END FROM legacy_sources") { source in
                guard allowed(), case let .integer(peer) = source[0], case let .text(key) = source[1],
                      case let .text(provenance) = source[2] else { throw Failure.invalid }
                let payload: Data?
                if case let .bytes(bytes) = source[3] { payload = bytes } else { payload = nil }
                guard Row.belongs(to: self.owner, peer: peer, key: key, provenance: provenance, payload: payload) else {
                    throw Failure.invalid
                }
            }
            // Build203 keeps the enrollment and current profile baselines.
            for table in Row.layout where table.name != "metadata" && table.name != "watched" {
                guard allowed() else { throw Failure.interrupted }
                try db.command("DELETE FROM \(table.name)")
                guard try db.scalar("SELECT 1 FROM \(table.name) LIMIT 1") == nil else { throw Failure.unavailable }
            }
            try db.command("DELETE FROM archive_record_ids WHERE table_name IN ('events','presence_events','presence_current','legacy_sources','gaps')")
            try db.command("INSERT OR REPLACE INTO metadata(key,value) VALUES('manual_history_clear','1')")
            // The account receipt must outlive a crash immediately before
            // COMMIT. Never leave an intent after a rejected stale review.
            try db.command("INSERT OR REPLACE INTO metadata(key,value) VALUES('legacy_clear_pending','1')")
            guard allowed() else { throw Failure.interrupted }
            try prepare()
            cleared = true
        }
        guard cleared else { throw Failure.unavailable }
    }

    private final class Connection {
        let handle: OpaquePointer
        var prepared = [String: OpaquePointer]()
        let encoder = JSONEncoder()

        init(legacy path: String) throws {
            var output: OpaquePointer?
            guard sqlite3_open_v2(path, &output, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let output else {
                if let output { sqlite3_close(output) }
                throw Failure.unavailable
            }
            self.handle = output
            sqlite3_busy_timeout(output, 100)
            try self.command("PRAGMA trusted_schema=OFF")
            try self.command("PRAGMA query_only=ON")
            for name in ["snapshots", "watched"] {
                guard try self.scalar("SELECT type FROM sqlite_master WHERE name=?", [.text(name)]) == .text("table") else {
                    throw Failure.invalid
                }
            }
        }

        init(path: String, key: Data, create: Bool, readOnly: Bool = false) throws {
            var output: OpaquePointer?
            let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
            guard key.count == 32, sqlite3_open_v2(path, &output, flags, nil) == SQLITE_OK, let output else {
                if let output { sqlite3_close(output) }
                throw Failure.unavailable
            }
            self.handle = output
            self.encoder.outputFormatting = [.sortedKeys]
            sqlite3_busy_timeout(output, 100)
            // SQLCipher has a different plaintext-header default inside
            // Postbox. Use connection-only settings, including during tests.
            let hex = key.map { String(format: "%02x", $0) }.joined()
            try self.command("PRAGMA key=\"x'\(hex)'\"")
            try self.command("PRAGMA cipher_plaintext_header_size=0")
            guard case let .text(version)? = try self.scalar("PRAGMA cipher_version"), !version.isEmpty else { throw Failure.unavailable }
            try self.command("PRAGMA trusted_schema=OFF")
            try self.command("PRAGMA foreign_keys=ON")
            try self.command("PRAGMA temp_store=MEMORY")
            try self.command("PRAGMA synchronous=FULL")
        }

        deinit {
            for statement in self.prepared.values { sqlite3_finalize(statement) }
            sqlite3_close(self.handle)
        }

        func command(_ sql: String) throws {
            guard sqlite3_exec(self.handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
        }

        private func statement(_ sql: String, _ arguments: [Value]) throws -> OpaquePointer {
            let result: OpaquePointer
            if let cached = self.prepared[sql] {
                result = cached
            } else {
                var query: OpaquePointer?
                guard sqlite3_prepare_v2(self.handle, sql, -1, &query, nil) == SQLITE_OK, let query else { throw Failure.unavailable }
                self.prepared[sql] = query
                result = query
            }
            guard sqlite3_bind_parameter_count(result) == arguments.count else { throw Failure.invalid }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in arguments.enumerated() {
                let index = Int32(offset + 1)
                let code: Int32
                switch value {
                case let .integer(number): code = sqlite3_bind_int64(result, index, number)
                case .null: code = sqlite3_bind_null(result, index)
                case let .text(string):
                    code = string.withCString { sqlite3_bind_text(result, index, $0, Int32(string.utf8.count), transient) }
                case let .bytes(data):
                    if data.isEmpty {
                        code = sqlite3_bind_zeroblob(result, index, 0)
                    } else {
                        code = data.withUnsafeBytes { sqlite3_bind_blob(result, index, $0.baseAddress, Int32(data.count), transient) }
                    }
                }
                guard code == SQLITE_OK else { throw Failure.unavailable }
            }
            return result
        }

        // Reuse a fixed set of statements. Release bound pages after each row.
        func walk(_ sql: String, _ arguments: [Value] = [], _ consume: ([Value]) throws -> Void) throws {
            let cursor = try self.statement(sql, arguments)
            defer { sqlite3_reset(cursor); sqlite3_clear_bindings(cursor) }
            while true {
                let code = sqlite3_step(cursor)
                if code == SQLITE_DONE { return }
                guard code == SQLITE_ROW else { throw Failure.unavailable }
                var values = [Value]()
                var remaining = 4 * 1024 * 1024
                for index in 0..<sqlite3_column_count(cursor) {
                    switch sqlite3_column_type(cursor, index) {
                    case SQLITE_NULL: values.append(.null)
                    case SQLITE_INTEGER: values.append(.integer(sqlite3_column_int64(cursor, index)))
                    case SQLITE_TEXT, SQLITE_BLOB:
                        let text = sqlite3_column_type(cursor, index) == SQLITE_TEXT
                        let length = Int(sqlite3_column_bytes(cursor, index))
                        guard length >= 0, length <= remaining else { throw Failure.invalid }
                        remaining -= length
                        let data: Data
                        if length == 0 {
                            data = Data()
                        } else {
                            guard let pointer = sqlite3_column_blob(cursor, index) else { throw Failure.unavailable }
                            data = Data(bytes: pointer, count: length)
                        }
                        if text {
                            guard let string = String(data: data, encoding: .utf8) else { throw Failure.invalid }
                            values.append(.text(string))
                        } else { values.append(.bytes(data)) }
                    default: throw Failure.invalid
                    }
                }
                try consume(values)
            }
        }

        func one(_ sql: String, _ arguments: [Value] = []) throws -> [Value]? {
            var result: [Value]?
            try self.walk(sql, arguments) { row in
                guard result == nil else { throw Failure.conflict }
                result = row
            }
            return result
        }

        func scalar(_ sql: String, _ arguments: [Value] = []) throws -> Value? {
            return try self.one(sql, arguments)?.first
        }

        func execute(_ sql: String, _ arguments: [Value]) throws {
            try self.walk(sql, arguments) { _ in throw Failure.invalid }
        }

        func metadata(_ key: String) throws -> Value? {
            return try self.scalar("SELECT value FROM metadata WHERE key=?", [.text(key)])
        }

        func verifyOwner(_ peer: Int64) throws {
            guard try self.metadata("schema_version") == .text("2"),
                  try self.metadata("account_peer_id") == .text(String(peer)),
                  try self.metadata("account_environment") == .text("production") else { throw Failure.invalid }
        }

        func schema(peer: Int64, create: Bool) throws -> String {
            if create {
                try self.command("CREATE TABLE metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                for (key, value) in [("schema_version","2"), ("account_peer_id",String(peer)), ("account_environment","production")] {
                    try self.execute("INSERT INTO metadata VALUES(?,?)", [.text(key), .text(value)])
                }
                for table in Row.layout.dropFirst() {
                    var fields = zip(table.names, table.types).map { name, type -> String in
                        let kind = type.uppercased() == "I" ? "INTEGER" : type.uppercased() == "B" ? "BLOB" : "TEXT"
                        return name + " " + kind + (type.isUppercase ? " NOT NULL" : "")
                    }
                    fields[0] = table.names[0] + " INTEGER PRIMARY KEY" + (table.immutable ? " AUTOINCREMENT" : "")
                    if table.reference != nil {
                        fields.append("UNIQUE(legacy_identity)")
                        fields.append("UNIQUE(legacy_source_id,legacy_ordinal)")
                    }
                    try self.command("CREATE TABLE \(table.name)(\(fields.joined(separator: ",")))")
                }
                try self.command("CREATE INDEX events_peer_sequence ON events(peer_id,sequence DESC)")
                try self.command("CREATE INDEX events_peer_kind_sequence ON events(peer_id,kind,sequence DESC)")
                try self.command("CREATE INDEX presence_peer_sequence ON presence_events(peer_id,sequence DESC)")
                try self.command("CREATE INDEX legacy_lookup ON legacy_sources(source_key,fingerprint)")
                try self.command("CREATE INDEX legacy_peer ON legacy_sources(peer_id,id)")
            }
            try self.verifyOwner(peer)
            for table in Row.layout {
                var names: [String] = []
                try self.walk("PRAGMA table_info(\(table.name))") { columns in
                    guard columns.count >= 2, case let .text(name) = columns[1] else { throw Failure.invalid }
                    names.append(name)
                }
                guard names == table.names else { throw Failure.invalid }
            }
            try self.command("CREATE TABLE IF NOT EXISTS archive_record_ids(identity TEXT PRIMARY KEY,table_name TEXT NOT NULL,local_id INTEGER NOT NULL,source_record BLOB NOT NULL)")
            try self.command("CREATE INDEX IF NOT EXISTS archive_local_record ON archive_record_ids(table_name,local_id)")
            if let old = try self.metadata("archive_origin_v1") {
                guard case let .text(origin) = old, UUID(uuidString: origin) != nil else { throw Failure.invalid }
                return origin
            }
            let origin = UUID().uuidString
            try self.execute("INSERT INTO metadata VALUES('archive_origin_v1',?)", [.text(origin)])
            return origin
        }
    }

    private func transact(create: Bool, clearing: JerkgramLegacyProfileHistoryToken? = nil,
                          compact: Bool = false, allowed: () -> Bool, body: (Connection, String) throws -> Void) throws {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        guard self.owner > 0, self.key.count == 32, allowed(),
              let token = clearing ?? lifecycle.token(instance: self.instance, accountPeerId: self.owner),
              token.instance == self.instance, token.accountPeerId == self.owner,
              token.recordId == self.record, !token.testingEnvironment else { throw Failure.unavailable }
        func valid() -> Bool {
            allowed() && (clearing == nil ? lifecycle.isCurrent(token) : lifecycle.isClearing(token))
        }
        let manager = FileManager.default
        if create {
            do {
                try manager.createDirectory(at: self.directory, withIntermediateDirectories: false,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        }
        let url = self.directory.appendingPathComponent("history-v2.sqlite")
        var parent = stat()
        guard lstat(self.directory.path, &parent) == 0 else {
            if !create && errno == ENOENT { return }
            throw Failure.unavailable
        }
        guard parent.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid }
        var found = false
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(url.path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.invalid }
                if suffix.isEmpty { found = true }
                guard found else { throw Failure.invalid }
            } else if errno != ENOENT { throw Failure.unavailable }
        }
        guard found || create else { return }
        guard valid() else { throw Failure.interrupted }
        if !found {
            // Publish only a closed, initialized database. A crash or
            // rejected first archive must not strand an unowned empty DB.
            let stage = self.directory.appendingPathComponent(".observer-" + UUID().uuidString)
            defer { try? manager.removeItem(at: stage) }
            do {
                let fresh = try Connection(path: stage.path, key: self.key, create: true)
                guard try fresh.scalar("PRAGMA journal_mode=DELETE") == .text("delete") else { throw Failure.unavailable }
                try fresh.command("BEGIN IMMEDIATE")
                _ = try fresh.schema(peer: self.owner, create: true)
                if let receipt = try JerkgramProfileClearReceipt.read(token) {
                    guard !receipt.pending else { throw Failure.interrupted }
                    try fresh.execute("INSERT INTO metadata VALUES('legacy_clear_receipt',?)", [.text(receipt.id)])
                }
                try fresh.command("COMMIT")
            }
            guard valid() else { throw Failure.interrupted }
            #if os(iOS)
            try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: stage.path)
            guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.unavailable }
            #else
            try manager.moveItem(at: stage, to: url)
            #endif
        }
        let db = try Connection(path: url.path, key: self.key, create: false)
        try db.verifyOwner(self.owner)
        guard try db.scalar("PRAGMA journal_mode=WAL") == .text("wal") else { throw Failure.unavailable }
        func transaction(_ work: () throws -> Void) throws {
            try db.command("BEGIN IMMEDIATE")
            var committed = false
            defer { if !committed { try? db.command("ROLLBACK") } }
            try work()
            var end = stat()
            guard valid(), lstat(self.directory.path, &end) == 0, parent.st_ino == end.st_ino, parent.st_dev == end.st_dev else {
                throw Failure.interrupted
            }
            try db.command("COMMIT")
            committed = true
            guard sqlite3_get_autocommit(db.handle) != 0, valid() else { throw Failure.interrupted }
        }
        try transaction {
            if clearing == nil {
                guard try db.metadata("legacy_clear_pending") == nil else { throw Failure.interrupted }
                if let receipt = try JerkgramProfileClearReceipt.read(token) {
                    guard !receipt.pending, try db.metadata("legacy_clear_receipt") == .text(receipt.id) else {
                        throw Failure.interrupted
                    }
                }
            }
            let origin = try db.schema(peer: self.owner, create: false)
            try body(db, origin)
        }
        if compact {
            // Build203 reclaims space through SQLCipher only after COMMIT.
            // A busy reader or full disk leaves the clear intent recoverable.
            func checkpoint() throws {
                guard valid(), let result = try db.one("PRAGMA wal_checkpoint(TRUNCATE)"),
                      result.first == .integer(0) else { throw Failure.unavailable }
            }
            try checkpoint()
            try db.command("VACUUM")
            try checkpoint()
        }
    }

    private static func save(_ row: Row, local: Int64, db: Connection) throws {
        try db.execute("INSERT INTO archive_record_ids(identity,table_name,local_id,source_record) VALUES(?,?,?,?)",
            [.text(row.identity), .text(row.table), .integer(local), .bytes(try db.encoder.encode(row))])
    }

    private static func mapped(_ data: Data, table: String) throws -> Row {
        guard let row = jerkgramEditableObservation(Row.self, from: data),
              row.table == table, row.isValid else { throw Failure.invalid }
        return row
    }

    /// Keep a stable origin identity through local renumbering. Resolve the
    /// source link before exposing any row, even when the row was imported.
    private static func localValues(_ row: Row, table: Table, db: Connection) throws -> [Value] {
        var values = row.values
        if let source = row.legacySourceIdentity, let index = table.reference {
            guard let mapping = try db.one("SELECT local_id,source_record FROM archive_record_ids WHERE identity=? AND table_name='legacy_sources'", [.text(source)]),
                  case let .integer(local) = mapping[0], case let .bytes(raw) = mapping[1] else { throw Failure.invalid }
            let original = try self.mapped(raw, table: "legacy_sources")
            guard original.identity == source, original.values[0] == values[index], original.values[1] == values[1] else { throw Failure.invalid }
            values[index] = .integer(local)
        }
        return values
    }

    public func export(allowed: () -> Bool, emit: (Row) throws -> Void) throws {
        try self.writer.sync {
            try self.transact(create: false, allowed: allowed) { db, origin in
                for table in Row.layout.dropFirst() {
                    let key = table.names[0]
                    let columns = table.columns
                    let byId = "SELECT identity,source_record FROM archive_record_ids WHERE table_name=? AND local_id=? ORDER BY identity LIMIT 1"
                    try db.walk("SELECT \(columns) FROM \(table.name) ORDER BY \(key)") { values in
                        guard allowed(), case let .integer(local) = values[0] else { throw Failure.interrupted }
                        if table.immutable, let pair = try db.one(byId, [.text(table.name), .integer(local)]) {
                            guard case let .bytes(bytes) = pair[1] else { throw Failure.invalid }
                            let original = try Self.mapped(bytes, table: table.name)
                            let current = try Self.localValues(original, table: table, db: db)
                            guard pair[0] == .text(original.identity), original.isValid(for: self.owner),
                                  try Self.equivalent(current, values, table: table, db: db) else { throw Failure.conflict }
                            try emit(original)
                        } else {
                            var source: String?
                            if let index = table.reference, case let .integer(id) = values[index] {
                                guard let linked = try db.one(byId, [.text("legacy_sources"), .integer(id)]),
                                      case let .text(identity) = linked[0] else { throw Failure.invalid }
                                source = identity
                            }
                            let row = Row(table: table.name, identity: "\(origin):\(table.name):\(local)",
                                values: values, legacySourceIdentity: source)
                            guard row.isValid(for: self.owner) else { throw Failure.invalid }
                            if table.immutable { try Self.save(row, local: local, db: db) }
                            try emit(row)
                        }
                    }
                }
            }
        }
    }

    /// An event may occur in multiple exports. Only the local row id
    /// and an equivalent source's local id may differ across origins.
    private static func equivalent(_ live: [Value], _ values: [Value], table: Table, db: Connection) throws -> Bool {
        if live.dropFirst() == values.dropFirst() { return true }
        guard let index = table.reference, case .integer = live[index], case .integer = values[index],
              live[index] != values[index] else { return false }
        for i in live.indices.dropFirst() where i != index && live[i] != values[i] { return false }
        let sql = "SELECT peer_id,source_key,fingerprint,payload,provenance FROM legacy_sources WHERE id=?"
        guard let original = try db.one(sql, [live[index]]) else { return false }
        return try db.one(sql, [values[index]]) == original
    }

    private static func apply(_ row: Row, table: Table, db: Connection) throws {
        let values = try self.localValues(row, table: table, db: db)
        let lookup = "SELECT \(table.columns) FROM \(table.name) WHERE \(table.names[0])=?"
        if table.immutable {
            if let stored = try db.one("SELECT table_name,local_id,source_record FROM archive_record_ids WHERE identity=?", [.text(row.identity)]) {
                guard stored[0] == .text(row.table), case let .bytes(data) = stored[2],
                      try self.mapped(data, table: table.name) == row,
                      let actual = try db.one(lookup, [stored[1]]), try self.equivalent(actual, values, table: table, db: db) else { throw Failure.conflict }
                return
            }
            if table.reference != nil, case let .text(identity) = values[values.count - 1],
               let live = try db.one("SELECT \(table.columns) FROM \(table.name) WHERE legacy_identity=?", [.text(identity)]) {
                guard case let .integer(existing) = live[0], try self.equivalent(live, values, table: table, db: db) else {
                    throw Failure.conflict
                }
                try self.save(row, local: existing, db: db)
                return
            }
        } else if try db.one(lookup, [values[0]]) != nil {
            // watched and presence_current describe a local current state.
            // Import missing peers only, never roll an existing state back.
            return
        }
        let skip = table.immutable ? 1 : 0
        let columns = table.names.dropFirst(skip).joined(separator: ",")
        let parameters = Array(values.dropFirst(skip))
        let slots = Array(repeating: "?", count: parameters.count).joined(separator: ",")
        try db.execute("INSERT INTO \(table.name)(\(columns)) VALUES(\(slots))", parameters)
        guard sqlite3_changes(db.handle) == 1 else { throw Failure.unavailable }
        let local = table.immutable ? Value.integer(sqlite3_last_insert_rowid(db.handle)) : values[0]
        guard let actual = try db.one(lookup, [local]), actual.dropFirst(skip) == values.dropFirst(skip) else { throw Failure.unavailable }
        if table.immutable, case let .integer(id) = local { try self.save(row, local: id, db: db) }
    }

    public func restore(allowed: @escaping () -> Bool, read: (_ append: (Row) throws -> Void) throws -> Void) throws {
        try self.writer.sync {
            try self.transact(create: true, allowed: allowed) { db, _ in
                var lastTable = 0
                try read { row in
                    guard allowed(), row.isValid(for: self.owner), let index = Row.tables.firstIndex(of: row.table),
                          index >= lastTable, index > 0 else { throw Failure.invalid }
                    lastTable = index
                    try Self.apply(row, table: Row.layout[index], db: db)
                }
            }
        }
    }
}

// MARK: Build203 source migration

extension JerkgramProfileArchiveStore {
    private typealias Source = Row.LegacyKey
    private typealias Entry = [String: Any]

    /// The timestamp describes observation. A gift issue date or the time
    /// of import cannot place historical values on the observation timeline.
    private static func records(_ value: Any, source: Source) throws -> (String, [(Int64, Entry)]) {
        let opaque: (String, [(Int64, Entry)]) = ("legacy-unparsed-preserved", [])
        guard let data = value as? Data, let json = try? JSONSerialization.jsonObject(with: data) else { return opaque }
        var events: [Entry]
        if source.family == "profile" || source.family == "personal_channel" {
            guard let history = json as? Entry, let prior = history["events"] as? [Entry],
                  let current = history["current"] as? Entry else { return opaque }
            events = prior
            let last = try prior.last.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            if try JSONSerialization.data(withJSONObject: current, options: [.sortedKeys]) != last {
                events.append(current)
            }
        } else if let array = json as? [Entry] {
            events = array
        } else if let record = json as? Entry {
            events = [record]
        } else {
            return opaque
        }
        var result = [(Int64, Entry)]()
        for event in events {
            guard let seconds = (event["observedAt"] ?? event["firstObservedAt"]) as? NSNumber else {
                return ("legacy-observation-time-unknown", [])
            }
            guard let time = Int64(seconds.stringValue), String(cString: seconds.objCType) != "c",
                  source.family != "presence" || event["status"] is String else { return opaque }
            let (milliseconds, overflow) = time.multipliedReportingOverflow(by: 1000)
            guard !overflow else { return opaque }
            result.append((milliseconds, event))
        }
        return ("legacy-unverified-observation", result)
    }

    private static func insertSource(_ key: String, peer: Int64, payload: Data, provenance: String, db: Connection) throws -> Value {
        try db.execute("INSERT INTO legacy_sources(peer_id,source_key,fingerprint,payload,provenance) VALUES(?,?,?,?,?)",
            [.integer(peer), .text(key), .text(Row.legacyFingerprint(payload)), .bytes(payload), .text(provenance)])
        return .integer(sqlite3_last_insert_rowid(db.handle))
    }

    /// Keep exact repetitions within one source but share the same occurrence
    /// across versions. Do not equate unrelated entries on a hash match.
    private static func migrate(_ source: Source, value: Any, db: Connection, valid: () -> Bool) throws {
        let payload = try PropertyListSerialization.data(fromPropertyList: ["value": value], format: .binary, options: 0)
        let lookup = "SELECT 1 FROM legacy_sources WHERE source_key=? AND fingerprint=? AND payload=? LIMIT 1"
        guard try db.scalar(lookup, [.text(source.key), .text(Row.legacyFingerprint(payload)), .bytes(payload)]) == nil else { return }
        let (provenance, records) = try self.records(value, source: source)
        let parent = try self.insertSource(source.key, peer: source.peer, payload: payload, provenance: provenance, db: db)
        let presence = source.family == "presence"
        let table = presence ? "presence_events" : "events"
        var occurrences = [Data: Int]()
        next: for (ordinal, record) in records.enumerated() {
            guard valid() else { throw Failure.interrupted }
            let (time, entry) = record
            let bytes = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            let base = "\(source.key):\(Row.legacyFingerprint(bytes)):\(occurrences[bytes, default: 0])"
            occurrences[bytes, default: 0] += 1
            var id = base
            var collision = 0
            while let prior = try db.scalar("SELECT payload FROM \(table) WHERE legacy_identity=?", [.text(id)]) {
                if prior == .bytes(bytes) { continue next }
                collision += 1
                id = "\(base):collision:\(collision)"
            }
            let prefix: [Value] = [.integer(source.peer), .integer(time)]
            let suffix: [Value] = [parent, .integer(Int64(ordinal)), .text(id)]
            if presence {
                guard let status = entry["status"] as? String else { throw Failure.invalid }
                let hidden = (entry["isHidden"] as? Bool) == true
                let until = (entry["until"] as? NSNumber).map { Value.integer($0.int64Value) } ?? .null
                let activity = (entry["lastActivity"] as? NSNumber)?.int64Value ?? 0
                let fields: [Value] = [.text(status), .integer(hidden ? 1 : 0), until, .integer(activity), .bytes(bytes)]
                try db.execute("INSERT INTO presence_events(peer_id,observed_at_ms,status,hidden,until_value,last_activity,source,payload,legacy_source_id,legacy_ordinal,legacy_identity) VALUES(?,?,?,?,?,?,'legacy-unverified',?,?,?,?)", prefix + fields + suffix)
            } else {
                let fields: [Value] = [.text("legacy_" + source.family), .text(provenance + ":" + source.key),
                                       .bytes(bytes), .bytes(Data("[]".utf8))]
                try db.execute("INSERT INTO events(peer_id,observed_at_ms,kind,source,payload,changed_fields,legacy_source_id,legacy_ordinal,legacy_identity) VALUES(?,?,?,?,?,?,?,?,?)", prefix + fields + suffix)
            }
        }
    }

    private func migrateDefaults(_ values: [String: Any], token: JerkgramLegacyProfileHistoryToken,
                                 allowed: () -> Bool) throws {
        guard try JerkgramProfileClearReceipt.read(token) == nil else { return }
        let keys = values.keys.compactMap { Source($0, owner: self.owner) }.sorted { $0.key < $1.key }
        func valid() -> Bool { allowed() && JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token) }
        for start in stride(from: 0, to: keys.count, by: 64) {
            try self.transact(create: true, allowed: valid) { db, _ in
                guard try db.metadata("manual_history_clear") == nil else { return }
                for source in keys[start...].prefix(64) {
                    guard valid(), let value = values[source.key] else { throw Failure.interrupted }
                    try Self.migrate(source, value: value, db: db, valid: valid)
                }
            }
        }
    }

    func refreshForExport(_ values: [String: Any], token: JerkgramLegacyProfileHistoryToken, allowed: () -> Bool) throws {
        try self.writer.sync {
            guard token.instance == self.instance, token.accountPeerId == self.owner, token.recordId == self.record,
                  !token.testingEnvironment, allowed(), JerkgramLegacyProfileHistoryLifecycle.shared.isCurrent(token) else {
                throw Failure.interrupted
            }
            try self.migrateDefaults(values, token: token, allowed: allowed)
            if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                try self.migrateObserver(in: support, token: token, allowed: allowed)
            }
        }
    }

    /// V1 is an account-filtered local source, never a path from an archive.
    /// Purely historical values cannot serve as a new baseline for a contact.
    func migrateObserver(in support: URL, token: JerkgramLegacyProfileHistoryToken, allowed: () -> Bool = { true }) throws {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        func valid() -> Bool {
            token.instance == self.instance && token.accountPeerId == self.owner && token.recordId == self.record &&
                !token.testingEnvironment && allowed() && lifecycle.isCurrent(token)
        }
        guard valid(), try JerkgramProfileClearReceipt.read(token) == nil else { return }
        var url = support
        for component in ["Jerkgram", "ProfileTimeMachine", "observer-v1.sqlite"] {
            url.appendPathComponent(component)
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return }
                throw Failure.unavailable
            }
            if component == "observer-v1.sqlite" {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.invalid }
            } else if info.st_mode & S_IFMT != S_IFDIR { throw Failure.invalid }
        }
        let source = try Connection(legacy: url.path)
        try source.command("BEGIN")
        defer { try? source.command("ROLLBACK") }
        for table in ["snapshots", "watched"] {
            let enroll = table == "watched"
            let query = enroll
                ? "SELECT peer_id,peer_id,started_at_ms,state,'' FROM watched WHERE account_id=? ORDER BY peer_id"
                : "SELECT sequence,peer_id,observed_at_ms,state,changed_keys FROM snapshots WHERE account_id=? ORDER BY sequence"
            var pending = [[Value]]()
            var size = 0
            func flushRows() throws {
                guard !pending.isEmpty else { return }
                try self.transact(create: true, allowed: valid) { db, _ in
                    guard try db.metadata("manual_history_clear") == nil else { return }
                    for row in pending {
                        guard valid() else { throw Failure.interrupted }
                        guard case let .integer(sequence) = row[0], case let .integer(peer) = row[1],
                              case let .integer(time) = row[2], case let .bytes(state) = row[3],
                              case let .text(changed) = row[4] else { throw Failure.invalid }
                        let key = "observer-v1:\(url.path):\(table):\(sequence)"
                        let fields: [String: Any] = ["table": table, "sequence": sequence, "peer_id": peer,
                            "account_id": self.owner, "observed_at_ms": time, "state": state, "changed_keys": changed]
                        var found = false
                        try db.walk("SELECT payload FROM legacy_sources WHERE source_key=?", [.text(key)]) { stored in
                            guard !found, case let .bytes(bytes) = stored[0],
                                  let previous = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? NSDictionary else { return }
                            found = previous.isEqual(fields as NSDictionary)
                        }
                        if !found {
                            let payload = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
                            let origin = "legacy-observer-v1-unverified"
                            let parent = try Self.insertSource(key, peer: peer, payload: payload, provenance: origin, db: db)
                            try db.execute("INSERT INTO events(peer_id,observed_at_ms,kind,source,payload,changed_fields,legacy_source_id,legacy_ordinal) VALUES(?,?,?,?,?,?,?,0)",
                                [row[1], row[2], .text("legacy_observer_" + table), .text(origin), row[3], .bytes(Data("[]".utf8)), parent])
                        }
                        if enroll {
                            try db.execute("INSERT OR IGNORE INTO watched(peer_id,started_at_ms,state) VALUES(?,?,?)",
                                           [row[1], row[2], .bytes(Data("{}".utf8))])
                        }
                    }
                }
                pending.removeAll(keepingCapacity: true)
                size = 0
            }
            try source.walk(query, [.integer(self.owner)]) { row in
                guard valid() else { throw Failure.interrupted }
                pending.append(row)
                if case let .bytes(state) = row[3] { size += state.count }
                if case let .text(keys) = row[4] { size += keys.utf8.count }
                if pending.count == 64 || size >= 4 * 1024 * 1024 { try flushRows() }
            }
            try flushRows()
        }
    }
}
