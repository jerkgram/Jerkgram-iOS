import Foundation

/// Build 203 schema 1. This logical format contains names and local relation
/// metadata only. An archive cannot establish message existence or ownership.
struct PersonalTagTransfer: Codable, Equatable {
    struct Tag: Codable, Equatable {
        let id: String
        let name: String
    }

    struct Link: Codable, Equatable {
        let tagId: String
        let messageId: Int32
        let timestamp: Int32
        let threadId: Int64?
    }

    struct Destination {
        let tags: [Tag]
        let membershipCount: Int
        let assigned: (Int32) throws -> Set<String>
        // The authorized native owner supplies current local metadata or nil.
        let resolve: (Int32) throws -> (timestamp: Int32, threadId: Int64?)?
    }

    struct Changes: Equatable {
        var newTags: [Tag] = []
        var newLinks: [Link] = []
        var preservedNames = 0
        var existing = 0
        var deferred = 0
    }

    enum Failure: Error { case owner, limit, invalid, conflict }

    let schema: Int
    let peer: Int64
    let testing: Bool
    let tags: [Tag]
    let memberships: [Link]

    static let maximumLinks = 10_000
    fileprivate static let maximumBytes = 4 * 1024 * 1024

    static func name(_ text: String) throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.utf8.count <= 256, name.count <= 64,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              name.unicodeScalars.contains(where: { $0.properties.generalCategory != .format && !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            throw Failure.invalid
        }
        return name
    }

    fileprivate static func tagIndices(_ tags: [Tag]) throws -> [String: Int] {
        guard tags.count <= 256 else { throw Failure.limit }
        var indices: [String: Int] = [:]
        var names = Set<String>()
        for (index, tag) in tags.enumerated() {
            // String equality is canonical, but the table stores the original
            // UTF-8 bytes. A decomposed name can exceed the wire limit even
            // when its equal NFC spelling fits.
            guard tag.id.utf8.count == 36, UUID(uuidString: tag.id)?.uuidString.lowercased() == tag.id,
                  tag.name.utf8.count <= 256, try self.name(tag.name) == tag.name,
                  indices.updateValue(index, forKey: tag.id) == nil, names.insert(tag.name).inserted else { throw Failure.invalid }
        }
        return indices
    }
}

/// The same opaque, base64-encoded field used by settings archives in 1.3.1.
/// No message body or native reaction is part of the interchange.
public struct PersonalTagPayload: Codable, Equatable {
    private typealias Failure = PersonalTagTransfer.Failure

    // The archive reader validates and orders these references once, before
    // entering Postbox. Keep the immutable input, including its original
    // ordering and skipped links, for confirmation and round trips.
    private struct Reference {
        let messageId: Int32
        let membership: UInt16
        let tag: UInt8
    }

    let source: PersonalTagTransfer
    private let ordered: [Reference]
    public var owner: Int64 { self.source.peer }
    public var tagCount: Int { self.source.tags.count }
    public var linkCount: Int { self.source.memberships.count }

    init(_ source: PersonalTagTransfer) throws {
        guard source.schema == 1, source.peer > 0, !source.testing else { throw Failure.owner }
        guard source.memberships.count <= PersonalTagTransfer.maximumLinks else { throw Failure.limit }
        let indices = try PersonalTagTransfer.tagIndices(source.tags)
        var ordered: [Reference] = []
        ordered.reserveCapacity(source.memberships.count)
        var sorted = true
        for (index, link) in source.memberships.enumerated() {
            guard link.messageId > 0, let tag = indices[link.tagId] else { throw Failure.invalid }
            if let last = ordered.last, last.messageId > link.messageId { sorted = false }
            // At most 10,000 memberships and 256 tags.
            ordered.append(Reference(messageId: link.messageId, membership: UInt16(index), tag: UInt8(tag)))
        }
        if !sorted { ordered.sort { $0.messageId < $1.messageId } }
        var start = 0
        for (index, link) in ordered.enumerated() {
            if ordered[start].messageId != link.messageId { start = index }
            guard start != index else { continue }
            let first = source.memberships[Int(ordered[start].membership)]
            let value = source.memberships[Int(link.membership)]
            guard first.timestamp == value.timestamp, first.threadId == value.threadId else { throw Failure.conflict }
            guard index - start < 16, !ordered[start ..< index].contains(where: { $0.tag == link.tag }) else { throw Failure.invalid }
        }
        self.source = source
        self.ordered = ordered
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        return lhs.source == rhs.source
    }

    public init(from decoder: Decoder) throws {
        let bytes = try decoder.singleValueContainer().decode(Data.self)
        guard bytes.count <= PersonalTagTransfer.maximumBytes else { throw Failure.limit }
        try self.init(JSONDecoder().decode(PersonalTagTransfer.self, from: bytes))
    }

    public func encode(to encoder: Encoder) throws {
        let wire = JSONEncoder()
        wire.outputFormatting = .sortedKeys
        let bytes = try wire.encode(self.source)
        guard bytes.count <= PersonalTagTransfer.maximumBytes else { throw Failure.limit }
        var container = encoder.singleValueContainer()
        try container.encode(bytes)
    }

    /// The active owner, catalogue, existing assignments and native message
    /// metadata must all be checked anew inside each transaction.
    func changes(peer: Int64, testing: Bool, destination: PersonalTagTransfer.Destination, allowed: () -> Bool = { true }) throws -> PersonalTagTransfer.Changes {
        guard self.owner == peer, self.source.testing == testing else { throw Failure.owner }
        let known = try PersonalTagTransfer.tagIndices(destination.tags)
        guard (0...100_000).contains(destination.membershipCount) else { throw Failure.invalid }
        let names = Dictionary(uniqueKeysWithValues: destination.tags.map { ($0.name, $0.id) })
        var used = Set<String>()
        var mapping: [String] = []
        mapping.reserveCapacity(self.tagCount)
        var result = PersonalTagTransfer.Changes()
        for tag in self.source.tags {
            let id: String
            if known[tag.id] != nil {
                id = tag.id
                if names[tag.name] != id { result.preservedNames += 1 }
            } else if let local = names[tag.name] {
                id = local
            } else {
                guard known.count + result.newTags.count < 256 else { throw Failure.limit }
                id = tag.id
                result.newTags.append(tag)
            }
            guard used.insert(id).inserted else { throw Failure.conflict }
            mapping.append(id)
        }
        var index = 0
        var missing: [String] = []
        while index < self.ordered.count {
            let id = self.ordered[index].messageId
            guard allowed() else { throw Failure.owner }
            let existing = try destination.assigned(id)
            guard existing.count <= 16, existing.allSatisfy({ known[$0] != nil }) else { throw Failure.invalid }
            missing.removeAll(keepingCapacity: true)
            while index < self.ordered.count && self.ordered[index].messageId == id {
                let target = mapping[Int(self.ordered[index].tag)]
                index += 1
                if existing.contains(target) {
                    result.existing += 1
                } else {
                    missing.append(target)
                }
            }
            guard !missing.isEmpty else { continue }
            guard let local = try destination.resolve(id) else {
                result.deferred += missing.count
                continue
            }
            guard existing.count + missing.count <= 16 else { throw Failure.limit }
            for tag in missing {
                result.newLinks.append(.init(tagId: tag, messageId: id, timestamp: local.timestamp, threadId: local.threadId))
            }
        }
        return result
    }
}

public struct PersonalTagInventory: Equatable {
    let owner: Int64
    let revision: Int64
    public let count: Int
    public let links: Int
    public var withinExportLimit: Bool { self.links <= PersonalTagTransfer.maximumLinks }
}

/// One cursor per subscription. Only metadata crosses transaction boundaries.
/// No transaction, ValueBox or rendered message survives a page.
public struct PersonalTagExport {
    fileprivate let inventory: PersonalTagInventory
    fileprivate var after = Data([4])
    fileprivate var links: [PersonalTagTransfer.Link] = []
    fileprivate var finished = false

    public init(matching inventory: PersonalTagInventory) {
        self.inventory = inventory
    }
}

public struct PersonalTagMerge: Equatable {
    // Equal change counts need not describe the same input. Keep the immutable
    // value (shared Swift arrays) only for the lifetime of the confirmation.
    fileprivate let input: PersonalTagPayload
    let revision: Int64
    let changes: PersonalTagTransfer.Changes
    public let resultingLinks: Int
    public var withinExportLimit: Bool { self.resultingLinks <= PersonalTagTransfer.maximumLinks }
    public var names: Int { self.changes.newTags.count }
    public var links: Int { self.changes.newLinks.count }
    public var unavailable: Int { self.changes.deferred }
    public var retainedNames: Int { self.changes.preservedNames }
    public var resultingRevision: Int64 {
        // prepare() checks the upper bound before admitting any mutation.
        self.revision + (self.names + self.links > 0 && self.withinExportLimit ? 1 : 0)
    }
}

/// Build 203 binary relations. Read for user-selected transfers and confirmed Saved Messages deletions.
/// The table is private to the account's existing Postbox transaction.
struct PersonalTagArchiveTable {
    typealias Transfer = PersonalTagTransfer
    typealias Failure = Transfer.Failure
    typealias Resolver = (Int32) -> (timestamp: Int32, threadId: Int64?)?
    struct Revision: Codable {
        let schema: Int32
        let revision: Int64
    }
    private struct Catalogue {
        var tags: [Transfer.Tag] = []
        var order: [String: Int32] = [:]
        var counts: [String: Int32] = [:]
        var revision: Int64 = 0
        var next: Int32 = 0
        var edges: Int32 = 0
        // Fresh proof for this transaction only, never taken from a preview.
        var confirmedEmpty = false
    }

    let box: ValueBox
    let peer: Int64
    private let table = ValueBoxTable(id: 0x4a470001, keyType: .binary, compactValuesOnCreation: false)

    init(box: ValueBox, peer: Int64) {
        self.box = box
        self.peer = peer
    }

    private func key(_ bytes: Data) -> ValueBoxKey {
        let key = ValueBoxKey(length: bytes.count)
        key.setData(0, value: bytes)
        return key
    }

    private func packed<T: FixedWidthInteger>(_ number: T) -> Data {
        var v = number.bigEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    private func number<T: FixedWidthInteger>(_ bytes: Data, _ index: Int, _: T.Type) -> T {
        return bytes[index ..< index + MemoryLayout<T>.size].reduce(T.zero) { ($0 << 8) | T(truncatingIfNeeded: $1) }
    }

    private func uuid(_ id: String) throws -> Data {
        guard var raw = UUID(uuidString: id)?.uuid else { throw Failure.invalid }
        return withUnsafeBytes(of: &raw) { Data($0) }
    }

    private func identifier(_ data: Data) throws -> String {
        guard data.count == 16 else { throw Failure.invalid }
        let b = Array(data)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString.lowercased()
    }

    private func read(_ bytes: Data) throws -> Data? {
        guard let value = self.box.get(self.table, key: self.key(bytes)) else { return nil }
        guard value.length <= 273 else { throw Failure.invalid }
        return value.makeData()
    }

    private func rows(_ prefix: Data, maximum: Int) throws -> [(Data, Data)] {
        let start = self.key(prefix)
        var values: [(Data, Data)] = []
        var invalid = false
        self.box.range(self.table, start: start, end: start.successor, values: { key, value in
            guard key.length <= 29, value.length <= 273, values.count < maximum else {
                invalid = true
                return false
            }
            values.append((key.getData(0, length: key.length), value.makeData()))
            return true
        }, limit: maximum + 1)
        guard !invalid else { throw Failure.invalid }
        return values
    }

    private func catalogue() throws -> Catalogue {
        guard self.peer > 0 else { throw Failure.owner }
        var result = Catalogue()
        guard let meta = try self.read(Data([0])) else {
            // Without metadata, even one orphan or future key forbids
            // bootstrap. SqliteValueBox stops at the first key.
            var empty = true
            self.box.scan(self.table, keys: { _ in
                empty = false
                return false
            })
            guard empty else { throw Failure.invalid }
            result.confirmedEmpty = true
            return result
        }
        guard meta.count == 28, self.number(meta, 0, Int32.self) == 1, self.number(meta, 4, Int64.self) == self.peer else { throw Failure.owner }
        result.edges = self.number(meta, 12, Int32.self)
        result.revision = self.number(meta, 16, Int64.self)
        result.next = self.number(meta, 24, Int32.self)
        guard (0 ... 100_000).contains(result.edges), result.revision >= 0, result.revision < Int64.max, result.next >= 0 else { throw Failure.invalid }
        for (key, value) in try self.rows(Data([1]), maximum: 256) {
            let id = try self.identifier(Data(key.dropFirst()))
            guard (17 ... 272).contains(value.count), self.number(value, 0, Int32.self) == 1,
                  self.number(value, 12, Int32.self) == Int32(value.count - 16),
                  let name = String(data: Data(value.dropFirst(16)), encoding: .utf8) else { throw Failure.invalid }
            let order = self.number(value, 4, Int32.self)
            let count = self.number(value, 8, Int32.self)
            guard order >= 0, order < result.next, count >= 0, count <= result.edges else { throw Failure.invalid }
            result.tags.append(.init(id: id, name: name))
            result.order[id] = order
            result.counts[id] = count
        }
        guard result.counts.values.reduce(0, +) == result.edges else { throw Failure.invalid }
        let order = result.order
        result.tags.sort { (order[$0.id] ?? 0, $0.id) < (order[$1.id] ?? 0, $1.id) }
        return result
    }

    private func stamp(_ link: Transfer.Link) -> Data {
        return packed(link.timestamp ^ Int32.min) + packed(Int32(0)) + packed(link.messageId)
    }

    private func record(_ link: Transfer.Link, count: Int32) -> Data {
        var result = packed(Int32(1)) + packed(self.peer) + packed(Int32(0))
        result += packed(link.messageId) + packed(link.timestamp)
        result.append(link.threadId == nil ? 0 : 1)
        result += packed(link.threadId ?? 0) + packed(count)
        return result
    }

    private func indices(_ link: Transfer.Link, time: Data, messageId: Data) -> [Data] {
        let thread = packed((link.threadId ?? 0) ^ Int64.min)
        var indices = [Data([5]) + time, Data([6, link.threadId == nil ? 0 : 1]) + thread + messageId]
        if link.threadId != nil { indices.append(Data([7]) + thread + time) }
        return indices
    }

    // Removal stages exactly the keys already verified here. Nothing is
    // deleted until every message and the resulting catalogue pass validation.
    private func relations(_ id: Int32, catalogue: Catalogue, stageRemoval: (Data) -> Void = { _ in }) throws -> [Transfer.Link] {
        let messageId = packed(id)
        let edges = try self.rows(Data([2]) + messageId, maximum: 16)
        let card = Data([4]) + messageId
        guard let source = try self.read(card) else {
            guard edges.isEmpty else { throw Failure.invalid }
            return []
        }
        guard let first = edges.first, source.count == 37 else { throw Failure.invalid }
        let time = self.number(source, 20, Int32.self)
        let thread = source[24] == 0 ? nil : self.number(source, 25, Int64.self)
        let firstTag = Data(first.0.dropFirst(5))
        let message = Transfer.Link(tagId: try self.identifier(firstTag), messageId: id, timestamp: time, threadId: thread)
        let stamp = self.stamp(message)
        let single = record(message, count: 1)
        guard source == (edges.count == 1 ? single : record(message, count: Int32(edges.count))) else { throw Failure.invalid }
        stageRemoval(card)
        for key in indices(message, time: stamp, messageId: messageId) {
            guard try read(key) == messageId else { throw Failure.invalid }
            stageRemoval(key)
        }
        return try edges.enumerated().map { index, pair in
            let (key, value) = pair
            let bytes = index == 0 ? firstTag : Data(key.dropFirst(5))
            let tag = index == 0 ? message.tagId : try self.identifier(bytes)
            let reverse = Data([3]) + bytes + stamp
            guard value == Data([1]), (catalogue.counts[tag] ?? 0) > 0, try self.read(reverse) == single else { throw Failure.invalid }
            stageRemoval(key)
            stageRemoval(reverse)
            return Transfer.Link(tagId: tag, messageId: id, timestamp: time, threadId: thread)
        }
    }

    func inventory() throws -> PersonalTagInventory {
        let catalogue = try self.catalogue()
        return PersonalTagInventory(owner: self.peer, revision: catalogue.revision, count: catalogue.tags.count, links: Int(catalogue.edges))
    }

    func exportPage(_ cursor: inout PersonalTagExport, limit: Int = 128, resolve: Resolver, allowed: () -> Bool) throws -> PersonalTagPayload? {
        guard !cursor.finished, allowed(), (1...128).contains(limit) else { throw Failure.invalid }
        let catalogue = try self.catalogue()
        let expected = cursor.inventory
        guard expected.owner == self.peer, expected.revision == catalogue.revision,
              expected.count == catalogue.tags.count, expected.links == Int(catalogue.edges),
              expected.withinExportLimit else { throw Failure.conflict }

        var keys: [Data] = []
        var invalid = false
        self.box.range(self.table, start: self.key(cursor.after), end: self.key(Data([5])), keys: { key in
            guard key.length == 5 else { invalid = true; return false }
            keys.append(key.getData(0, length: 5))
            return true
        }, limit: limit + 1)
        guard !invalid else { throw Failure.invalid }
        // Stage the entire page, so a failed row cannot advance the cursor.
        var page: [Transfer.Link] = []
        for key in keys.prefix(limit) {
            let id = self.number(key, 1, Int32.self)
            guard id > 0, allowed(), let current = resolve(id) else { throw Failure.conflict }
            let links = try self.relations(id, catalogue: catalogue)
            guard !links.isEmpty else { throw Failure.conflict }
            // Export never needs to mutate the catalogue or open the filter
            // first. The live Saved message owns its timestamp and thread.
            for link in links {
                page.append(Transfer.Link(tagId: link.tagId, messageId: id, timestamp: current.timestamp, threadId: current.threadId))
            }
        }
        guard allowed(), page.count + cursor.links.count <= expected.links else { throw Failure.conflict }
        if keys.count > limit {
            cursor.links.append(contentsOf: page)
            cursor.after = keys[limit - 1]
            return nil
        }
        let all = cursor.links + page
        guard all.count == expected.links else { throw Failure.invalid }
        var counts = catalogue.counts
        for link in all { counts[link.tagId, default: 0] -= 1 }
        guard counts.values.allSatisfy({ $0 == 0 }) else { throw Failure.invalid }
        let payload = Transfer(schema: 1, peer: self.peer, testing: false, tags: catalogue.tags, memberships: all)
        let result = try PersonalTagPayload(payload)
        cursor.finished = true
        cursor.links.removeAll()
        return result
    }

    func prepare(_ payload: PersonalTagPayload, resolve: @escaping Resolver, applying preview: PersonalTagMerge? = nil, allowed: () -> Bool) throws -> PersonalTagMerge {
        guard payload.owner == self.peer, allowed() else { throw Failure.owner }
        if let preview, preview.input != payload { throw Failure.conflict }
        var catalogue = try self.catalogue()
        if let preview, preview.revision != catalogue.revision { throw Failure.conflict }
        let current = catalogue
        var prior: [Int32: (first: Transfer.Link, count: Int)] = [:]
        let destination = Transfer.Destination(tags: catalogue.tags, membershipCount: Int(catalogue.edges), assigned: { id in
            if current.confirmedEmpty { return [] }
            let links = try self.relations(id, catalogue: current)
            if let first = links.first { prior[id] = (first, links.count) }
            return Set(links.map(\.tagId))
        }, resolve: resolve)
        let changes = try payload.changes(peer: self.peer, testing: false, destination: destination, allowed: allowed)
        guard allowed() else { throw Failure.owner }
        let plan = PersonalTagMerge(input: payload, revision: catalogue.revision, changes: changes,
                                    resultingLinks: Int(catalogue.edges) + changes.newLinks.count)
        if let preview, changes != preview.changes || plan.resultingLinks != preview.resultingLinks { throw Failure.conflict }
        // Keep legacy catalogues readable and deletions operational. A preview
        // can explain a refusal. No mutation may cross the portable limit.
        guard plan.withinExportLimit else {
            guard preview == nil else { throw Failure.limit }
            return plan
        }
        guard !changes.newTags.isEmpty || !changes.newLinks.isEmpty else { return plan }
        guard catalogue.revision < Int64.max - 1, Int64(catalogue.next) + Int64(changes.newTags.count) <= Int64(Int32.max) else { throw Failure.limit }
        if current.confirmedEmpty && preview == nil { return plan }
        var changed = Set<String>()
        for tag in changes.newTags {
            catalogue.order[tag.id] = catalogue.next
            catalogue.next += 1
            changed.insert(tag.id)
        }

        // Pack each distinct UUID once. The parallel array holds only shared
        // Data references, even when thousands of links use the same tag.
        var cache: [String: Data] = [:]
        var tags: [Data] = []
        tags.reserveCapacity(changes.newLinks.count)
        var moves: [IndexMove] = []
        var capacity = 2 * changes.newLinks.count
        var last: Int32?
        for link in changes.newLinks {
            if link.messageId != last {
                guard allowed() else { throw Failure.owner }
                last = link.messageId
                if let original = prior[link.messageId]?.first {
                    if link.threadId != original.threadId || link.timestamp != original.timestamp {
                        let existing = try relations(link.messageId, catalogue: current)
                        let move = try indexMove(existing, to: link)
                        if preview != nil { moves.append(move) }
                    }
                    capacity += 1
                } else {
                    capacity += link.threadId == nil ? 3 : 4
                }
            }
            if let cached = cache[link.tagId] {
                tags.append(cached)
            } else {
                let tag = try self.uuid(link.tagId)
                cache[link.tagId] = tag
                tags.append(tag)
                changed.insert(link.tagId)
            }
            if preview != nil { catalogue.counts[link.tagId, default: 0] += 1 }
        }
        var staged: [(Data, Data)] = []
        if !current.confirmedEmpty {
            if preview != nil { staged.reserveCapacity(capacity) }
            try self.linkRows(changes.newLinks, tags: tags, prior: prior, writing: preview != nil, check: { key in
                guard allowed() else { throw Failure.owner }
                guard !box.exists(table, key: self.key(key)) else { throw Failure.conflict }
            }, emit: { staged.append(($0, $1)) })
        }
        guard allowed() else { throw Failure.owner }
        guard preview != nil else { return plan }
        catalogue.tags += changes.newTags
        catalogue.edges += Int32(changes.newLinks.count)
        let metadata = try self.catalogueWrites(catalogue, changed: changed)
        guard allowed() else { throw Failure.owner }
        // Postbox does not roll back a throwing closure. Only infallible
        // emission remains. A verified empty table needs no staged rows.
        func put(_ key: Data, _ value: Data) {
            box.set(table, key: self.key(key), value: ReadBuffer(data: value))
        }
        if current.confirmedEmpty {
            self.linkRows(changes.newLinks, tags: tags, prior: prior, writing: true, check: { _ in }, emit: put)
        } else {
            for move in moves { apply(move) }
            for (key, value) in staged { put(key, value) }
        }
        for (key, value) in metadata { put(key, value) }
        return plan
    }

    private struct IndexMove {
        var removed: [Data] = []
        var written: [(Data, Data)] = []
    }

    /// The caller has just validated every existing direction with relations().
    /// Only secondary keys move. The message id, tag UUIDs and counts stay put.
    /// Stage the whole change so an import preview or a collision writes nothing.
    private func indexMove(_ existing: [Transfer.Link], to target: Transfer.Link) throws -> IndexMove {
        guard let old = existing.first, old.messageId == target.messageId else { throw Failure.invalid }
        let id = packed(old.messageId)
        let from = stamp(old)
        let to = stamp(target)
        let before = indices(old, time: from, messageId: id)
        let after = indices(target, time: to, messageId: id)
        var move = IndexMove()
        for path in before where !after.contains(path) { move.removed.append(path) }
        for path in after where !before.contains(path) {
            guard try read(path) == nil else { throw Failure.invalid }
            move.written.append((path, id))
        }
        let single = record(target, count: 1)
        for link in existing {
            let prefix = Data([3]) + (try uuid(link.tagId))
            if from != to {
                guard try read(prefix + to) == nil else { throw Failure.invalid }
                move.removed.append(prefix + from)
            }
            move.written.append((prefix + to, single))
        }
        move.written.append((Data([4]) + id, record(target, count: Int32(existing.count))))
        return move
    }

    private func apply(_ move: IndexMove) {
        for path in move.removed { erase(path) }
        for (path, value) in move.written { put(path, value) }
    }

    private func linkRows(_ links: [Transfer.Link], tags: [Data], prior: [Int32: (first: Transfer.Link, count: Int)],
                          writing: Bool, check: (Data) throws -> Void, emit: (Data, Data) -> Void) rethrows {
        var index = 0
        while index < links.count {
            let start = index
            let first = links[start]
            let id = first.messageId
            let existing = prior[id]
            let messageId = packed(id)
            let time = stamp(first)
            let single = writing ? record(first, count: 1) : Data()
            while index < links.count && links[index].messageId == id {
                let tag = tags[index]
                index += 1
                let reverse = Data([3]) + tag + time
                try check(reverse)
                if writing {
                    emit(Data([2]) + messageId + tag, Data([1]))
                    emit(reverse, single)
                }
            }
            if writing {
                let count = Int32((existing?.count ?? 0) + index - start)
                emit(Data([4]) + messageId, count == 1 ? single : record(first, count: count))
            }
            if existing == nil {
                for key in indices(first, time: time, messageId: messageId) {
                    try check(key)
                    if writing { emit(key, messageId) }
                }
            }
        }
    }

    private func catalogueWrites(_ catalogue: Catalogue, changed: Set<String>) throws -> [(Data, Data)] {
        guard catalogue.revision < Int64.max - 1 else { throw Failure.limit }
        var writes: [(Data, Data)] = []
        for tag in catalogue.tags where changed.contains(tag.id) {
            guard let order = catalogue.order[tag.id] else { throw Failure.invalid }
            let name = Data(tag.name.utf8)
            guard (1...256).contains(name.count) else { throw Failure.invalid }
            var value = packed(Int32(1)) + packed(order) + packed(catalogue.counts[tag.id] ?? 0)
            value += packed(Int32(name.count)) + name
            writes.append((Data([1]) + (try uuid(tag.id)), value))
        }
        var meta = packed(Int32(1)) + packed(peer) + packed(catalogue.edges)
        meta += packed(catalogue.revision + 1) + packed(catalogue.next)
        writes.append((Data([0]), meta))
        return writes
    }

    // The count of memberships bounds the number of linked messages. A clear
    // only needs those keys, not a second copy of every 37-byte record.
    private func linkedMessageIds(maximum: Int) throws -> Set<Int32> {
        var ids = Set<Int32>()
        var invalid = false
        let start = self.key(Data([4]))
        self.box.range(self.table, start: start, end: start.successor, keys: { key in
            guard key.length == 5, ids.count < maximum else {
                invalid = true
                return false
            }
            let id = key.getInt32(1)
            guard id > 0 else {
                invalid = true
                return false
            }
            ids.insert(id)
            return true
        }, limit: maximum + 1)
        guard !invalid else { throw Failure.invalid }
        return ids
    }

    // A history hole, scheduled message, another thread or a missing local
    // message is not evidence of deletion. Intersect the actual native removal
    // journal with this archive, then reject ids reinserted in this transaction.
    func removeCleared(_ operations: [MessageHistoryOperation], stillStored: (MessageId) -> Bool) throws -> PreferencesEntry? {
        guard !operations.isEmpty, self.box.exists(self.table, key: self.key(Data([0]))) else { return nil }
        let catalogue = try self.catalogue()
        guard catalogue.edges > 0 else { return nil }
        // Never scan 100,000 rows just because 129 messages were cleared.
        // Count the operation batches without traversing their entries.
        let limit = max(128, Int(catalogue.edges))
        var removed = 0
        for case let .Remove(entries) in operations {
            removed += entries.count
            if removed > limit { break }
        }
        var linked = removed > limit ? try self.linkedMessageIds(maximum: Int(catalogue.edges)) : nil
        var seen = Set<Int32>()
        var deleted = Set<Int32>()
        operationsLoop: for operation in operations {
            guard case let .Remove(entries) = operation else { continue }
            for (index, _, _) in entries {
                let id = index.id
                guard id.peerId.toInt64() == self.peer, id.namespace == 0, id.id > 0 else { continue }
                if linked != nil {
                    if linked?.isEmpty == true { break operationsLoop }
                    guard linked?.remove(id.id) != nil else { continue }
                } else {
                    guard seen.insert(id.id).inserted, self.box.exists(self.table, key: self.key(Data([4]) + self.packed(id.id))) else { continue }
                }
                if !stillStored(id) { deleted.insert(id.id) }
            }
        }
        guard !deleted.isEmpty else { return nil }
        return try self.removeMatching(deleted, catalogue: catalogue)
    }

    func removeDeleted(_ ids: [Int32]) throws -> PreferencesEntry? {
        guard !ids.isEmpty, self.box.exists(self.table, key: self.key(Data([0]))) else { return nil }
        let matching = Set(ids.lazy.filter { id in
            id > 0 && self.box.exists(self.table, key: self.key(Data([4]) + self.packed(id)))
        })
        guard !matching.isEmpty else { return nil }
        return try self.removeMatching(matching, catalogue: self.catalogue())
    }

    private func removeMatching(_ matching: Set<Int32>, catalogue: Catalogue) throws -> PreferencesEntry {
        var catalogue = catalogue
        var changed = Set<String>()
        // Retain the verified keys contiguously until the last check.
        // Each key is at most 29 bytes (rows() enforces this for stored
        // keys). One tag and a thread use 5+13+14+21+21+29 bytes plus
        // six length bytes. Additional tags may grow the buffer.
        var removals = [UInt8]()
        removals.reserveCapacity(109 * min(matching.count, Int(catalogue.edges)))
        for id in matching {
            let links = try self.relations(id, catalogue: catalogue, stageRemoval: { key in
                removals.append(UInt8(key.count))
                key.withUnsafeBytes { removals.append(contentsOf: $0) }
            })
            guard !links.isEmpty else { throw Failure.invalid }
            for link in links {
                guard let count = catalogue.counts[link.tagId], count > 0 else { throw Failure.invalid }
                catalogue.counts[link.tagId] = count - 1
                catalogue.edges -= 1
                changed.insert(link.tagId)
            }
        }
        let writes = try self.catalogueWrites(catalogue, changed: changed)
        guard let revision = PreferencesEntry(Revision(schema: 1, revision: catalogue.revision + 1)) else { throw Failure.invalid }
        // No throwing operations after this point. Keep empty user-created tags.
        removals.withUnsafeBytes { bytes in
            var cursor = 0
            while cursor < bytes.count {
                let key = ValueBoxKey(length: Int(bytes[cursor]))
                cursor += 1
                key.setBytes(0, value: UnsafeRawBufferPointer(rebasing: bytes[cursor ..< cursor + key.length]))
                box.remove(table, key: key, secure: true)
                cursor += key.length
            }
        }
        for (key, value) in writes { box.set(table, key: self.key(key), value: ReadBuffer(data: value)) }
        return revision
    }
}

public enum LocalSavedTagsError: Error, Equatable {
    case invalidName, duplicateName, invalidTag, tagNotFound, invalidMessage
    case wrongAccount, tagLimit, messageTagLimit, membershipLimit, batchLimit
    case invalidPage, corruptStore, unavailable
}

public struct LocalSavedTag: Equatable {
    // Older versions encoded both the reaction and the title in one field.
    // Normalize only for matching. Preserve the native spelling on disk.
    // Keep existing UUIDs and the on-disk name schema. A document id is
    // stable even when the file reference / animation is evicted or renewed.
    public static func customSymbol(_ id: Int64) -> String {
        return "\u{2063}tg-emoji:\(id)"
    }

    public static func customId(_ name: String) -> Int64? {
        let marker = "\u{2063}tg-emoji:"
        guard name.hasPrefix(marker) else { return nil }
        let token = name.prefix(while: { $0 != " " })
        guard let id = Int64(token.dropFirst(marker.count)), id != 0,
              token == customSymbol(id) else { return nil }
        return id
    }

    public static func reactionPrefix(_ name: String) -> String? {
        if let id = customId(name) { return customSymbol(id) }
        guard reactionKey(name) != nil else { return nil }
        return String(name.prefix(1))
    }

    public static func title(_ name: String) -> String {
        return String(name.dropFirst(reactionPrefix(name)?.count ?? 0)).trimmingCharacters(in: .whitespaces)
    }

    public static func reactionKey(_ name: String) -> String? {
        if let id = customId(name) { return customSymbol(id) }
        guard let head = name.first, name.count == 1 || name.dropFirst().first == " ",
              head.unicodeScalars.contains(where: { $0.value > 127 && $0.properties.isEmoji }) else { return nil }
        return String(head).replacingOccurrences(of: "\u{FE0F}", with: "")
    }

    public let id: String
    public let name: String
    public let order: Int32
    public let count: Int32
}


public struct LocalSavedTagsCatalogue {
    public let tags: [LocalSavedTag]
    public let totalMembershipCount: Int32
    public let revision: Int64

    // A native reaction has no UUID. A collision, even with an empty
    // legacy tag, must be resolved by the user in the full catalogue.
    public var pickerSymbols: [String: Int] {
        var unique: [String: LocalSavedTag] = [:]
        var ambiguous = Set<String>()
        for tag in tags {
            guard let key = LocalSavedTag.reactionKey(tag.name) else { continue }
            if unique.updateValue(tag, forKey: key) != nil { ambiguous.insert(key) }
        }
        var result: [String: Int] = [:]
        for (key, tag) in unique where tag.count > 0 && !ambiguous.contains(key) {
            if let symbol = LocalSavedTag.reactionPrefix(tag.name) { result[symbol] = Int(tag.count) }
        }
        return result
    }
}


// UI mutations and portable transfers share the exact same table, codec,
// relation checks, catalogue and revision. Writes run only in checked SQL.
extension PersonalTagArchiveTable {
    enum Edit {
        case create(String)
        case rename(String, String)
        case delete(String)
        case reaction(String, String?, [Int32], Bool)
        case createAssigned(String, [Int32])
        case assign(String, [Int32], Bool)
        case refresh([Int32])
    }

    struct Page {
        let links: [Transfer.Link]
        let earlier: Transfer.Link?
        let later: Transfer.Link?
        let count: Int32
        let revision: Int64
    }

    private func checkedCatalogue() throws -> Catalogue {
        let result = try self.catalogue()
        _ = try Transfer.tagIndices(result.tags)
        return result
    }

    func liveCatalogue() throws -> LocalSavedTagsCatalogue {
        let current = try checkedCatalogue()
        let tags = try current.tags.map { tag -> LocalSavedTag in
            guard let order = current.order[tag.id], let count = current.counts[tag.id] else { throw Failure.invalid }
            return LocalSavedTag(id: tag.id, name: tag.name, order: order, count: count)
        }
        return LocalSavedTagsCatalogue(tags: tags, totalMembershipCount: current.edges, revision: current.revision)
    }

    func assignments(_ ids: Set<Int32>) throws -> [Int32: [String]] {
        guard ids.count <= 1000 else { throw LocalSavedTagsError.batchLimit }
        let current = try checkedCatalogue()
        var result: [Int32: [String]] = [:]
        for id in ids {
            guard id > 0 else { throw LocalSavedTagsError.invalidMessage }
            result[id] = try relations(id, catalogue: current).map(\.tagId)
        }
        return result
    }

    private func range(_ start: ValueBoxKey, _ end: ValueBoxKey, limit: Int) throws -> [(Data, Data)] {
        var result: [(Data, Data)] = []
        var invalid = false
        self.box.range(self.table, start: start, end: end, values: { key, value in
            guard key.length == 29, value.length == 37, result.count < limit else {
                invalid = true
                return false
            }
            result.append((key.getData(0, length: 29), value.makeData()))
            return true
        }, limit: limit)
        guard !invalid else { throw Failure.invalid }
        return result
    }

    private func resolveReverse(_ pair: (Data, Data), tag: String, prefix: Data, current: Catalogue) throws -> Transfer.Link {
        let id = number(pair.0, 25, Int32.self)
        guard id > 0, let link = try relations(id, catalogue: current).first(where: { $0.tagId == tag }),
              prefix + stamp(link) == pair.0, record(link, count: 1) == pair.1 else { throw Failure.invalid }
        return link
    }

    func page(tag: String, anchor: Transfer.Link?, revision: Int64?, earlier: Bool, limit: Int) throws -> Page {
        let current = try checkedCatalogue()
        guard let count = current.counts[tag] else { throw LocalSavedTagsError.tagNotFound }
        guard (1 ... 45).contains(limit), (anchor == nil && revision == nil)
                || (anchor?.tagId == tag && revision == current.revision) else { throw LocalSavedTagsError.invalidPage }
        let prefix = Data([3]) + (try uuid(tag))
        let first = key(prefix)
        let end = first.successor
        let start = anchor.map { key(prefix + stamp($0)) } ?? (earlier ? end : first)
        let rows = try range(start, earlier ? first : end, limit: limit + 1)
        guard rows.count <= count, anchor != nil || rows.count == min(Int(count), limit + 1) else { throw Failure.invalid }
        let links = try rows.prefix(limit).map { try resolveReverse($0, tag: tag, prefix: prefix, current: current) }
        var previous: Transfer.Link?
        var next: Transfer.Link?
        if let a = links.first, let b = links.last {
            let oldest = earlier ? b : a
            let newest = earlier ? a : b
            let hasPrevious = earlier ? rows.count > limit : !(try range(key(prefix + stamp(oldest)), first, limit: 1)).isEmpty
            let hasNext = earlier ? !(try range(key(prefix + stamp(newest)), end, limit: 1)).isEmpty : rows.count > limit
            if hasPrevious { previous = oldest }
            if hasNext { next = newest }
        }
        return Page(links: links, earlier: previous, later: next, count: count, revision: current.revision)
    }

    private func put(_ path: Data, _ data: Data) {
        box.set(table, key: key(path), value: ReadBuffer(data: data))
    }

    private func erase(_ path: Data) {
        box.remove(table, key: key(path), secure: true)
    }

    // Only the checked import transaction can call this method in production.
    // Throwing aborts that transaction, including a partially streamed delete.
    func edit(_ edit: Edit, expected: (id: String, name: String)? = nil, resolve: Resolver, allowed: () -> Bool) throws -> (LocalSavedTag?, Int64, PreferencesEntry?) {
        var current = try checkedCatalogue()
        guard current.revision < Int64.max - 1, allowed() else { throw Failure.conflict }
        // A stale editor must not overwrite a rename, deletion or migration.
        if let expected, !current.tags.contains(where: { $0.id == expected.id && $0.name == expected.name }) {
            throw LocalSavedTagsError.unavailable
        }
        var changed = Set<String>()
        var created: LocalSavedTag?
        func label(_ value: String, excluding id: String? = nil) throws -> String {
            guard let name = try? Transfer.name(value) else { throw LocalSavedTagsError.invalidName }
            guard !current.tags.contains(where: { $0.id != id && $0.name == name }) else { throw LocalSavedTagsError.duplicateName }
            return name
        }
        func create(_ text: String) throws -> String {
            let name = try label(text)
            guard current.tags.count < 256 else { throw LocalSavedTagsError.tagLimit }
            if current.next == Int32.max {
                for (offset, tag) in current.tags.enumerated() {
                    current.order[tag.id] = Int32(offset)
                    changed.insert(tag.id)
                }
                current.next = Int32(current.tags.count)
            }
            let id = UUID().uuidString.lowercased()
            guard current.order[id] == nil else { throw Failure.conflict }
            created = LocalSavedTag(id: id, name: name, order: current.next, count: 0)
            current.tags.append(.init(id: id, name: name))
            current.order[id] = current.next
            current.next += 1
            changed.insert(id)
            current.counts[id] = 0
            return id
        }
        func assign(_ tag: String, _ input: [Int32], _ enabled: Bool) throws -> Bool {
            guard let count = current.counts[tag] else { throw LocalSavedTagsError.tagNotFound }
            guard input.count <= 1000 else { throw LocalSavedTagsError.batchLimit }
            let token = try uuid(tag)
            var adjusted = count
            let ids = Set(input)
            for id in ids {
                guard id > 0, allowed() else { throw LocalSavedTagsError.invalidMessage }
                let before = try relations(id, catalogue: current)
                let existing = before.first(where: { $0.tagId == tag })
                if enabled {
                    guard let native = resolve(id) else { throw LocalSavedTagsError.unavailable }
                    guard existing == nil else { continue }
                    guard before.count < 16 else { throw LocalSavedTagsError.messageTagLimit }
                    guard current.edges < 100_000 else { throw LocalSavedTagsError.membershipLimit }
                    let message = Transfer.Link(tagId: tag, messageId: id, timestamp: native.timestamp, threadId: native.threadId)
                    var prior: [Int32: (first: Transfer.Link, count: Int)] = [:]
                    if let stored = before.first {
                        if stored.timestamp != message.timestamp || stored.threadId != message.threadId {
                            apply(try indexMove(before, to: message))
                        }
                        prior[id] = (stored, before.count)
                    }
                    try self.linkRows([message], tags: [token], prior: prior, writing: true, check: { path in
                        guard try self.read(path) == nil else { throw Failure.invalid }
                    }, emit: put)
                    current.edges += 1
                    adjusted += 1
                } else if let existing {
                    guard adjusted > 0 else { throw Failure.invalid }
                    try detach(existing, token: token)
                    current.edges -= 1
                    adjusted -= 1
                }
            }
            guard adjusted != count else { return false }
            current.counts[tag] = adjusted
            changed.insert(tag)
            return true
        }
        switch edit {
        case let .create(text):
            _ = try create(text)
        case let .createAssigned(text, input):
            guard !input.isEmpty else { throw LocalSavedTagsError.invalidMessage }
            let id = try create(text)
            _ = try assign(id, input, true)
        case let .reaction(emoji, requested, input, toggle):
            guard let symbol = LocalSavedTag.reactionKey(emoji), LocalSavedTag.reactionPrefix(emoji) == emoji,
                  !input.isEmpty else { throw LocalSavedTagsError.invalidMessage }
            guard input.count <= 1000 else { throw LocalSavedTagsError.batchLimit }
            // Resolve and mutate the exact same catalogue. A stale UUID must never
            // silently create a replacement or target a neighbouring label.
            let matches = current.tags.filter { LocalSavedTag.reactionKey($0.name) == symbol }
            let id: String
            if let requested {
                guard matches.contains(where: { $0.id == requested }) else { throw LocalSavedTagsError.tagNotFound }
                id = requested
            } else if let match = matches.first {
                guard matches.count == 1 else { throw LocalSavedTagsError.duplicateName }
                id = match.id
            } else {
                id = try create(emoji)
            }
            var remove = toggle && created == nil
            if remove {
                for number in Set(input) {
                    guard allowed(), resolve(number) != nil else { throw LocalSavedTagsError.unavailable }
                    if try !relations(number, catalogue: current).contains(where: { $0.tagId == id }) {
                        remove = false
                        break
                    }
                }
            }
            guard try assign(id, input, !remove) else { return (nil, current.revision, nil) }
        case let .rename(tag, value):
            guard let index = current.tags.firstIndex(where: { $0.id == tag }) else { throw LocalSavedTagsError.tagNotFound }
            let name = try label(value, excluding: tag)
            guard name != current.tags[index].name else { return (nil, current.revision, nil) }
            if let key = LocalSavedTag.reactionKey(name), key != LocalSavedTag.reactionKey(current.tags[index].name),
               current.tags.contains(where: { $0.id != tag && LocalSavedTag.reactionKey($0.name) == key }) {
                throw LocalSavedTagsError.duplicateName
            }
            current.tags[index] = .init(id: tag, name: name)
            changed.insert(tag)
        case let .delete(tag):
            guard let count = current.counts[tag] else { throw LocalSavedTagsError.tagNotFound }
            let token = try uuid(tag)
            let prefix = Data([3]) + token
            var start = key(prefix)
            let end = start.successor
            var seen = 0
            while true {
                guard allowed() else { throw Failure.conflict }
                let chunk = try range(start, end, limit: 128)
                guard let last = chunk.last else { break }
                for row in chunk {
                    let link = try resolveReverse(row, tag: tag, prefix: prefix, current: current)
                    try detach(link, token: token)
                    seen += 1
                    guard seen <= count else { throw Failure.invalid }
                }
                start = key(last.0)
            }
            guard seen == count else { throw Failure.invalid }
            current.edges -= count
            erase(Data([1]) + token)
        case let .assign(tag, input, enabled):
            guard let count = current.counts[tag] else { throw LocalSavedTagsError.tagNotFound }
            guard input.count <= 1000 else { throw LocalSavedTagsError.batchLimit }
            let token = try uuid(tag)
            var adjusted = count
            let ids = Set(input)
            for id in ids {
                guard id > 0, allowed() else { throw LocalSavedTagsError.invalidMessage }
                let before = try relations(id, catalogue: current)
                let existing = before.first(where: { $0.tagId == tag })
                if enabled {
                    guard let native = resolve(id) else { throw LocalSavedTagsError.unavailable }
                    guard existing == nil else { continue }
                    guard before.count < 16 else { throw LocalSavedTagsError.messageTagLimit }
                    guard current.edges < 100_000 else { throw LocalSavedTagsError.membershipLimit }
                    let message = Transfer.Link(tagId: tag, messageId: id, timestamp: native.timestamp, threadId: native.threadId)
                    var prior: [Int32: (first: Transfer.Link, count: Int)] = [:]
                    if let stored = before.first {
                        if stored.timestamp != message.timestamp || stored.threadId != message.threadId {
                            apply(try indexMove(before, to: message))
                        }
                        prior[id] = (stored, before.count)
                    }
                    try self.linkRows([message], tags: [token], prior: prior, writing: true, check: { path in
                        guard try self.read(path) == nil else { throw Failure.invalid }
                    }, emit: put)
                    current.edges += 1
                    adjusted += 1
                } else if let existing {
                    guard adjusted > 0 else { throw Failure.invalid }
                    try detach(existing, token: token)
                    current.edges -= 1
                    adjusted -= 1
                }
            }
            guard adjusted != count else { return (nil, current.revision, nil) }
            current.counts[tag] = adjusted
            changed.insert(tag)
        case let .refresh(ids):
            guard ids.count <= 45 else { throw LocalSavedTagsError.batchLimit }
            var updated = false
            for id in Set(ids) {
                guard id > 0, let native = resolve(id), allowed() else { throw Failure.conflict }
                let links = try relations(id, catalogue: current)
                guard let first = links.first else { throw Failure.conflict }
                guard first.timestamp != native.timestamp || first.threadId != native.threadId else { continue }
                let target = Transfer.Link(tagId: first.tagId, messageId: id, timestamp: native.timestamp, threadId: native.threadId)
                apply(try indexMove(links, to: target))
                updated = true
            }
            if !updated { return (nil, current.revision, nil) }
        }
        guard allowed(), let revision = PreferencesEntry(Revision(schema: 1, revision: current.revision + 1)) else { throw Failure.conflict }
        for (path, data) in try catalogueWrites(current, changed: changed) { put(path, data) }
        return (created, current.revision + 1, revision)
    }

    private func detach(_ link: Transfer.Link, token: Data) throws {
        let id = packed(link.messageId)
        let card = Data([4]) + id
        guard let source = try read(card), source.count == 37 else { throw Failure.invalid }
        let count = number(source, 33, Int32.self)
        guard (1 ... 16).contains(count) else { throw Failure.invalid }
        let time = stamp(link)
        erase(Data([2]) + id + token)
        erase(Data([3]) + token + time)
        if count == 1 {
            erase(card)
            for path in indices(link, time: time, messageId: id) { erase(path) }
        } else {
            put(card, record(link, count: count - 1))
        }
    }
}
