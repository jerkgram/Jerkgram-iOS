import Foundation
import CoreFoundation

/// Build203 observer pages transport typed values, never SQL or a database.
/// Imported sequence numbers belong to the origin and are not local row ids.
public struct JerkgramProfileArchiveRow: Codable, Equatable {
    public enum Value: Codable, Equatable {
        case null, integer(Int64), text(String), bytes(Data)
    }

    public let table: String
    public let identity: String
    public let values: [Value]
    public let legacySourceIdentity: String?

    public init(table: String, identity: String, values: [Value], legacySourceIdentity: String? = nil) {
        self.table = table
        self.identity = identity
        self.values = values
        self.legacySourceIdentity = legacySourceIdentity
    }

    struct Table {
        let name: String
        let columns: String
        let types: [Character]
        let immutable: Bool
        let reference: Int?
        let names: [String]

        init(_ name: String, _ columns: String, _ types: String, immutable: Bool = false, reference: Int? = nil) {
            self.name = name
            self.columns = columns
            self.names = columns.components(separatedBy: ",")
            self.types = Array(types)
            self.immutable = immutable
            self.reference = reference
            precondition(self.names.count == self.types.count)
        }
    }

    // Uppercase is required. Lowercase permits SQL NULL, which is not an
    // empty blob or zero. Order also defines import dependencies.
    static let layout: [Table] = [
        Table("metadata", "key,value", "TT"),
        Table("legacy_sources", "id,peer_id,source_key,fingerprint,payload,provenance", "IITTBT", immutable: true),
        Table("watched", "peer_id,started_at_ms,state", "IIB"),
        Table("events", "sequence,peer_id,observed_at_ms,kind,source,payload,changed_fields,legacy_source_id,legacy_ordinal,legacy_identity",
              "IIITTBBiit", immutable: true, reference: 7),
        Table("presence_events", "sequence,peer_id,observed_at_ms,status,hidden,until_value,last_activity,source,payload,legacy_source_id,legacy_ordinal,legacy_identity",
              "IIITIiITbiit", immutable: true, reference: 9),
        Table("presence_current", "peer_id,status,hidden", "ITI"),
        Table("gaps", "sequence,observed_at_ms,dropped_count,reason", "IIIT", immutable: true)
    ]
    public static let tables = layout.map(\.name)

    /// Legacy Defaults sources encode both account and contact. A matching
    /// manifest alone must never authorize data from another account.
    public func isValid(for owner: Int64) -> Bool {
        guard owner > 0, self.isValid else { return false }
        guard self.table == "legacy_sources" else { return true }
        guard case let .integer(peer) = self.values[1], case let .text(key) = self.values[2],
              case let .text(provenance) = self.values[5], case let .bytes(payload) = self.values[4] else { return false }
        return Self.belongs(to: owner, peer: peer, key: key, provenance: provenance, payload: payload)
    }

    static func belongs(to owner: Int64, peer: Int64, key: String, provenance: String, payload: Data?) -> Bool {
        if key.hasPrefix("observer-v1:") {
            // A v1 database is shared by accounts. Inspect the archived source
            // itself. Never resolve a path from another installation.
            guard provenance == "legacy-observer-v1-unverified", let payload,
                  let fields = try? PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any],
                  let account = fields["account_id"] as? NSNumber, account.stringValue == String(owner),
                  let subject = fields["peer_id"] as? NSNumber, subject.stringValue == String(peer),
                  let table = fields["table"] as? String, table == "snapshots" || table == "watched",
                  let sequence = fields["sequence"] as? Int64,
                  table != "watched" || sequence == peer else { return false }
            return key.hasSuffix(":\(table):\(sequence)")
        }
        return LegacyKey(key, owner: owner)?.peer == peer
    }

    /// The same grammar controls local discovery, accepted archives and removal.
    struct LegacyKey {
        private static let prefixes = ["jerkgram.", "Jerkgram."]
        // Unlike device settings, historical Source keys are case-sensitive.
        // SHA-256 covers the complete ten-byte prefix, including its dot.
        private static let previousNamespace: [UInt8] = [
            0x1e, 0x6c, 0x3e, 0x6d, 0x6f, 0xc8, 0x3a, 0x1f, 0x51, 0xaa, 0x9d, 0x05, 0x3d, 0xd1, 0xc2, 0x4d,
            0x14, 0xbd, 0x2c, 0x76, 0x75, 0xf4, 0xc4, 0x0b, 0xa3, 0xdb, 0xd2, 0x5b, 0xdc, 0x54, 0xab, 0x81
        ]
        private static let families = [
            ("ProfileHistory.V11G", "profile"), ("ProfileIntel3.PersonalChannel", "personal_channel"),
            ("PresenceHistory1", "presence"), ("GiftHistory1", "gift"),
            ("PresenceGlobal1.KnownUser", "known_user")
        ]
        private static let labels = ["Snapshot", "History", "Started", "SessionStart", "Updated"]

        let key: String
        let peer: Int64
        let family: String

        static func namespace(in key: String) -> String? {
            if let prefix = prefixes.first(where: { key.hasPrefix($0) }) { return prefix }
            let prefix = key.utf8.prefix(10)
            guard prefix.count == 10, prefix.last == 46,
                  sha256Digest(Data(prefix)).elementsEqual(previousNamespace) else { return nil }
            return String(decoding: prefix, as: UTF8.self)
        }

        // Read a persistent value from this app only. A matching registration,
        // argument or global default cannot create a profile observation.
        static func persistedValue(for key: String) -> Any? {
            guard !key.utf8.contains(0) else { return nil }
            return key.withCString { bytes in
                guard let name = CFStringCreateWithCString(nil, bytes, CFStringBuiltInEncodings.UTF8.rawValue) else { return nil }
                return CFPreferencesCopyValue(name, kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
        }

        static func defaultsSnapshot() -> [String: Any] {
            let defaults = UserDefaults.standard
            if let domain = Bundle.main.bundleIdentifier, !domain.isEmpty {
                return defaults.persistentDomain(forName: domain) ?? [:]
            }
            // A standalone process has no bundle identifier. Filter its
            // merged key list against the same app domain as direct lookups.
            var result: [String: Any] = [:]
            for key in defaults.dictionaryRepresentation().keys where namespace(in: key) != nil {
                result[key] = persistedValue(for: key)
            }
            return result
        }

        init?(_ key: String, owner: Int64) {
            guard owner > 0, let prefix = Self.namespace(in: key) else { return nil }
            let name = key.dropFirst(prefix.count)
            self.key = key
            if name == "PresenceGlobal1.KnownUserIds.\(owner)" {
                self.peer = 0
                self.family = "known_user_ids"
                return
            }
            var parts = name.split(separator: ".", omittingEmptySubsequences: false)
            let intel = name.hasPrefix("ProfileIntel2.")
            if intel {
                guard let label = parts.popLast(), Self.labels.contains(String(label)) else { return nil }
            }
            guard let raw = parts.popLast(), let peer = Int64(raw), String(peer) == raw,
                  parts.popLast() == Substring(String(owner)) else { return nil }
            let base = parts.joined(separator: ".")
            if intel && base == "ProfileIntel2" { self.family = "profile_intel" }
            else if !intel, let family = Self.families.first(where: { $0.0 == base }) { self.family = family.1 }
            else { return nil }
            self.peer = peer
        }
    }

    public static func legacyFingerprint(_ bytes: Data) -> String {
        // Only a lookup accelerator. Equality is always checked on the payload.
        let hash = bytes.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return "fnv1a64:" + String(hash, radix: 16)
    }

    public var isValid: Bool {
        guard let shape = Self.layout.first(where: { $0.name == self.table }),
              !self.identity.isEmpty, self.identity.utf8.count <= 1024, !self.identity.utf8.contains(0),
              self.values.count == shape.types.count else { return false }
        for (value, type) in zip(self.values, shape.types) {
            switch value {
            case .null: if !type.isLowercase { return false }
            case .integer: if type != "I" && type != "i" { return false }
            case .text: if type != "T" && type != "t" { return false }
            case .bytes: if type != "B" && type != "b" { return false }
            }
        }
        if let source = self.legacySourceIdentity {
            guard let column = shape.reference, case .integer = self.values[column], !source.isEmpty,
                  source.utf8.count <= 1024, !source.utf8.contains(0) else { return false }
        } else if let column = shape.reference, self.values[column] != .null { return false }
        return true
    }
}
