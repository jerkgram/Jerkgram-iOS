import Foundation

/// Per-document artwork with an explicit origin and atomic revision. The
/// account directory supplies the other half of the identity. No title,
/// sender, history of searches, cookies or external image URLs are recorded.
struct TideCoverKey: Equatable, Sendable {
    let namespace: Int32
    let id: Int64
    var name: String { "file-\(namespace)-\(id).cover" }
}

enum TideCoverOrigin: Sendable {
    case manual, automatic, original
    var prefix: Data {
        switch self {
        case .manual: return Data("TideCover-1\n".utf8) // Every pre-220 choice was explicit.
        case .automatic: return Data("TideAutoC-1\n".utf8)
        case .original: return Data("TideLocal-1\n".utf8)
        }
    }
}

struct TideCoverFile: Sendable {
    let origin: TideCoverOrigin
    let revision: UUID
    let data: Data
}

enum TideCoverFailure: Error {
    case unavailable, invalid, conflict, full
}

struct TideCoverStore: Sendable {
    static let maxBytes = 8 * 1024 * 1024
    private let account: URL
    private let root: URL
    private let budget: Int

    init(account: URL, budget: Int = 128 * 1024 * 1024) {
        self.account = account.standardizedFileURL
        self.root = self.account.appendingPathComponent("JerkgramTide-Covers-v1", isDirectory: true)
        self.budget = max(0, budget)
    }

    private func attributes(_ url: URL, kind: FileAttributeType) throws -> Int {
        let attr = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attr[.type] as? FileAttributeType == kind,
              let count = attr[.size] as? NSNumber else { throw TideCoverFailure.unavailable }
        return count.intValue
    }

    private func directory(create: Bool) throws -> Bool {
        let fs = FileManager.default
        _ = try attributes(account, kind: .typeDirectory)
        if !fs.fileExists(atPath: root.path) {
            guard create else { return false }
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
        }
        _ = try attributes(root, kind: .typeDirectory)
        #if os(iOS)
        if create {
            var folder = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        #endif
        return true
    }

    // WebP is reserved for attributed RED covers. The Files picker
    // accepts JPEG/PNG only, including after inspecting the actual bytes.
    static func redImage(_ bytes: Data) -> Bool {
        (20...1_048_576).contains(bytes.count) && bytes.starts(with: "RIFF".utf8)
            && bytes.dropFirst(8).starts(with: "WEBPVP8".utf8)
    }

    static func supported(_ bytes: Data) -> Bool {
        guard (12...maxBytes).contains(bytes.count) else { return false }
        return redImage(bytes) || bytes.starts(with: [255, 216, 255]) || bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
    }

    @TideDisk
    func read(_ key: TideCoverKey) throws -> TideCoverFile? {
        try Task.checkCancellation()
        guard key.id != 0 else { throw TideCoverFailure.invalid }
        guard try directory(create: false) else { return nil }
        let url = root.appendingPathComponent(key.name)
        let size: Int
        do {
            size = try attributes(url, kind: .typeRegular)
        } catch CocoaError.fileReadNoSuchFile { return nil }
          catch CocoaError.fileNoSuchFile { return nil }
        let start = TideCoverOrigin.manual.prefix.count
        let header = start + 36
        guard size >= header, size <= header + Self.maxBytes else { throw TideCoverFailure.invalid }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count == size,
              let origin = [TideCoverOrigin.manual, .automatic, .original].first(where: { bytes.starts(with: $0.prefix) }),
              (origin == .original) == (size == header),
              let revision = UUID(uuidString: String(decoding: bytes[start..<header], as: UTF8.self)) else {
            throw TideCoverFailure.invalid
        }
        return TideCoverFile(origin: origin, revision: revision, data: bytes.subdata(in: header..<size))
    }

    /// Check the version that the user actually previewed under the same
    /// actor as the atomic replacement. A stale picker cannot undo a new edit.
    @TideDisk
    func replace(_ key: TideCoverKey, expected: UUID?, with data: Data?,
                 origin: TideCoverOrigin = .manual) throws -> UUID? {
        let old = try read(key)
        guard old?.revision == expected else { throw TideCoverFailure.conflict }
        if origin == .automatic {
            guard data != nil, old == nil || old?.origin == .automatic else { throw TideCoverFailure.conflict }
        }
        let url = root.appendingPathComponent(key.name)
        let fs = FileManager.default
        guard let data else {
            try Task.checkCancellation()
            if old != nil { try fs.removeItem(at: url) }
            return nil
        }
        guard origin == .original ? data.isEmpty : Self.supported(data) else { throw TideCoverFailure.invalid }
        _ = try directory(create: true)
        let revision = UUID()
        var bytes = origin.prefix
        bytes.append(contentsOf: revision.uuidString.utf8)
        bytes.append(data)
        // Leave at least half the normal allocation available for explicit choices.
        let automatic = origin == .automatic
        var remaining = (automatic ? budget / 2 : budget) - bytes.count
        let entries = try fs.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let count = entries.filter { $0.lastPathComponent != Self.ledgerName }.count
        guard count < (automatic ? 256 : 512) || old != nil else { throw TideCoverFailure.full }
        for item in entries where item.lastPathComponent != key.name && item.lastPathComponent != Self.ledgerName {
            try Task.checkCancellation()
            let size = try attributes(item, kind: .typeRegular)
            guard size <= remaining else { throw TideCoverFailure.full }
            remaining -= size
        }
        guard remaining >= 0 else { throw TideCoverFailure.full }
        try Task.checkCancellation()
        try protectedWrite(bytes, to: url)
        return revision
    }

    private func protectedWrite(_ bytes: Data, to url: URL) throws {
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
    }

    private static let ledgerName = "checks-v1.json"

    /// Reserve before network access. No search terms, paths or negative
    /// responses are persisted. All sessions of this account share one gate.
    @TideDisk
    func reserve(_ key: TideCoverKey, expected: UUID?, now: Date = Date()) throws -> Bool {
        let old = try read(key)
        guard old?.revision == expected, old == nil || old?.origin == .automatic else { return false }
        _ = try directory(create: true)
        let url = root.appendingPathComponent(Self.ledgerName)
        var recent: [String: Date]
        do {
            guard try attributes(url, kind: .typeRegular) <= 65536 else { return false }
            recent = try JSONDecoder().decode([String: Date].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile { recent = [:] }
          catch CocoaError.fileNoSuchFile { recent = [:] }
        let day: TimeInterval = 86400
        recent = recent.filter { now.timeIntervalSince($0.value) < day && $0.value <= now.addingTimeInterval(300) }
        guard recent.count < 240,
              recent.values.filter({ now.timeIntervalSince($0) < 3600 }).count < 40,
              !recent.values.contains(where: { now.timeIntervalSince($0) < 5 }) else { return false }
        if let prior = recent[key.name], now.timeIntervalSince(prior) < (old == nil ? 3600 : day) { return false }
        recent[key.name] = now
        try Task.checkCancellation()
        try protectedWrite(JSONEncoder().encode(recent), to: url)
        return true
    }
}
