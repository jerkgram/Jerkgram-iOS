import Foundation
import SwiftSignalKit
import XCTest
@testable import Postbox

final class PersonalTagTransferTests: XCTestCase {
    private typealias Transfer = PersonalTagTransfer
    private let a = "00000000-0000-0000-0000-000000000001"
    private let b = "00000000-0000-0000-0000-000000000002"

    private func decode(_ source: Transfer) throws -> PersonalTagPayload {
        return try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(JSONEncoder().encode(source)))
    }

    func testRenameIdentityDeferredAndExistingMemberships() throws {
        let source = Transfer(schema: 1, peer: 5, testing: false, tags: [.init(id: self.a, name: "Old"), .init(id: self.b, name: "Семья")], memberships: [
            .init(tagId: self.a, messageId: 7, timestamp: 2, threadId: nil),
            .init(tagId: self.b, messageId: 7, timestamp: 2, threadId: nil),
            .init(tagId: self.a, messageId: 8, timestamp: 3, threadId: nil)
        ])
        let input = try self.decode(source)
        XCTAssertEqual(input.source, source)
        XCTAssertEqual(try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(input)), input)
        let testing = Transfer(schema: 1, peer: 5, testing: true, tags: [], memberships: [])
        XCTAssertThrowsError(try self.decode(testing))
        let unowned = Transfer(schema: 1, peer: 0, testing: false, tags: [], memberships: [])
        XCTAssertThrowsError(try self.decode(unowned))
        let destination = Transfer.Destination(tags: [.init(id: self.a, name: "Current")], membershipCount: 1, assigned: { $0 == 7 ? [self.a] : [] }, resolve: { $0 == 7 ? (100, 4) : nil })
        XCTAssertThrowsError(try input.changes(peer: 6, testing: false, destination: destination))
        XCTAssertThrowsError(try input.changes(peer: 5, testing: true, destination: destination))
        let changes = try input.changes(peer: 5, testing: false, destination: destination)
        XCTAssertEqual(changes.preservedNames, 1)
        XCTAssertEqual(changes.existing, 1)
        XCTAssertEqual(changes.deferred, 1)
        XCTAssertEqual(changes.newTags, [source.tags[1]])
        XCTAssertEqual(changes.newLinks, [.init(tagId: self.b, messageId: 7, timestamp: 100, threadId: 4)])
    }

    func testRejectsAmbiguousMappingAndConflictingMetadataBeforeWriting() {
        let tags = [Transfer.Tag(id: self.a, name: "One"), Transfer.Tag(id: self.b, name: "Two")]
        let destination = Transfer.Destination(tags: [.init(id: self.a, name: "Two")], membershipCount: 0, assigned: { _ in [] }, resolve: { _ in nil })
        XCTAssertThrowsError(try self.decode(Transfer(schema: 1, peer: 5, testing: false, tags: tags, memberships: [])).changes(peer: 5, testing: false, destination: destination))
        let links = [Transfer.Link(tagId: self.a, messageId: 1, timestamp: 2, threadId: nil), Transfer.Link(tagId: self.b, messageId: 1, timestamp: 3, threadId: nil)]
        XCTAssertThrowsError(try self.decode(Transfer(schema: 1, peer: 5, testing: false, tags: tags, memberships: links)))
        XCTAssertThrowsError(try Transfer.name("\u{200b} "))
        XCTAssertThrowsError(try Transfer.name(String(repeating: "а", count: 65)))
        XCTAssertEqual(try Transfer.name(" 📎 "), "📎")
    }

    func testUnorderedInputValidatesEachMessageOnceAndKeepsSixteenTagBound() throws {
        let tags = (1...17).map { Transfer.Tag(id: UUID().uuidString.lowercased(), name: String($0)) }
        func link(_ index: Int, _ id: Int32) -> Transfer.Link {
            return Transfer.Link(tagId: tags[index].id, messageId: id, timestamp: 10, threadId: 3)
        }
        let links = [link(0, 2), link(0, 1)] + (1..<16).map { link($0, 2) }
        func payload(_ links: [Transfer.Link]) throws -> PersonalTagPayload {
            return try self.decode(Transfer(schema: 1, peer: 7, testing: false, tags: tags, memberships: links))
        }
        var visited: [Int32] = []
        let destination = Transfer.Destination(tags: [], membershipCount: 0, assigned: { _ in [] }, resolve: { id in
            visited.append(id)
            return (11, 4)
        })
        let input = try payload(links)
        XCTAssertEqual(input.source.memberships, links)
        XCTAssertNotEqual(input, try payload(Array(links.reversed())))
        let plan = try input.changes(peer: 7, testing: false, destination: destination)
        XCTAssertEqual(visited, [1, 2])
        XCTAssertEqual(plan.newLinks.count, 17)
        XCTAssertEqual(plan.newLinks.first?.messageId, 1)
        XCTAssertTrue(plan.newLinks.allSatisfy { $0.timestamp == 11 && $0.threadId == 4 })
        XCTAssertThrowsError(try payload(links + [link(16, 2)]))
        XCTAssertThrowsError(try payload(links + [link(0, 1)]))
        XCTAssertThrowsError(try payload(links + [.init(tagId: tags[1].id, messageId: 1, timestamp: 11, threadId: 3)]))
    }

    func testPreparedImportBoundsAndLiveDestination() throws {
        let tags = (1 ... 256).map { Transfer.Tag(id: UUID().uuidString.lowercased(), name: String($0)) }
        let links = (1 ... 10_000).reversed().map { id in
            Transfer.Link(tagId: tags[(id - 1) % tags.count].id, messageId: Int32(id), timestamp: 2, threadId: 7)
        }
        let source = Transfer(schema: 1, peer: 7, testing: false, tags: tags, memberships: links)
        let input = try self.decode(source)
        XCTAssertEqual(try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(input)).source, source)
        var calls = 0
        var thread: Int64 = 10
        let destination = Transfer.Destination(tags: [], membershipCount: 0, assigned: { _ in [] }, resolve: { id in
            calls += 1
            return (id, thread)
        })
        let first = try input.changes(peer: 7, testing: false, destination: destination)
        XCTAssertEqual(calls, links.count)
        XCTAssertEqual(first.newLinks.map(\.tagId), links.reversed().map(\.tagId))
        XCTAssertEqual(first.newLinks.map(\.messageId), links.reversed().map(\.messageId))
        thread = 11
        let second = try input.changes(peer: 7, testing: false, destination: destination)
        XCTAssertEqual(calls, 2 * links.count)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(second.newLinks.allSatisfy { $0.timestamp == $0.messageId && $0.threadId == thread })
        XCTAssertThrowsError(try self.decode(Transfer(schema: 1, peer: 7, testing: false, tags: tags,
            memberships: links + [.init(tagId: tags[0].id, messageId: 10_001, timestamp: 0, threadId: nil)])))
        XCTAssertThrowsError(try self.decode(Transfer(schema: 1, peer: 7, testing: false,
            tags: tags + [.init(id: self.a, name: "extra")], memberships: [])))
    }

    func testDecomposedSpellingCannotCreateAnUnreadableDefinition() throws {
        let name = String(repeating: "\u{1100}\u{1161}", count: 48)
        let normalized = try Transfer.name(name)
        XCTAssertEqual(name, normalized)
        XCTAssertGreaterThan(name.utf8.count, 256)
        XCTAssertLessThan(normalized.utf8.count, 256)
        let bad = Transfer(schema: 1, peer: 5, testing: false, tags: [.init(id: self.a, name: name)], memberships: [])
        XCTAssertThrowsError(try self.decode(bad))
        let good = Transfer(schema: 1, peer: 5, testing: false, tags: [.init(id: self.a, name: normalized)], memberships: [])
        XCTAssertEqual(try self.decode(good).source, good)
    }
}

private extension PersonalTagArchiveTable {
    func export(resolve: Resolver) throws -> PersonalTagPayload {
        var cursor = PersonalTagExport(matching: try self.inventory())
        while true {
            if let result = try self.exportPage(&cursor, resolve: resolve, allowed: { true }) { return result }
        }
    }
}

final class PersonalTagTableTests: XCTestCase {
    func testCorruptReverseIndexStopsClearBeforeDeletingAnyKey() {
        let queue = Queue(name: "PersonalTagTableTests.Corruption")
        let path = NSTemporaryDirectory() + "PersonalTags-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: path) }
        queue.sync {
            let storage = ValueBoxTable(id: 0x4a470001, keyType: .binary, compactValuesOnCreation: false)
            func snapshot(_ box: SqliteValueBox) -> [Data: Data] {
                var values: [Data: Data] = [:]
                box.scan(storage, values: { key, value in
                    values[key.getData(0, length: key.length)] = value.makeData()
                    return true
                })
                return values
            }
            func session(_ run: (SqliteValueBox, PersonalTagArchiveTable) throws -> Void) throws {
                let box = try XCTUnwrap(SqliteValueBox(basePath: path, queue: queue, isTemporary: false, isReadOnly: false,
                    useCaches: true, removeDatabaseOnError: false, encryptionParameters: nil, upgradeProgress: { _ in }))
                defer { box.internalClose() }
                box.begin()
                defer { box.commit() }
                try run(box, PersonalTagArchiveTable(box: box, peer: 9))
            }
            do {
                var expected: [Data: Data] = [:]
                let ids: [Int32] = [7, 8]
                let resolve: PersonalTagArchiveTable.Resolver = { ($0, 3) }
                try session { box, table in
                    let tag = UUID().uuidString.lowercased()
                    let payload = try PersonalTagPayload(PersonalTagTransfer(schema: 1, peer: 9, testing: false,
                        tags: [.init(id: tag, name: "A")], memberships: ids.map {
                            .init(tagId: tag, messageId: $0, timestamp: $0, threadId: 3)
                        }))
                    let plan = try table.prepare(payload, resolve: resolve, allowed: { true })
                    _ = try table.prepare(payload, resolve: resolve, applying: plan, allowed: { true })
                    XCTAssertEqual(try table.export(resolve: resolve), payload)
                    let reverse = try XCTUnwrap(snapshot(box).keys.first(where: { $0.first == 3 && $0.last == 8 }))
                    let key = ValueBoxKey(length: reverse.count)
                    key.setData(0, value: reverse)
                    box.set(storage, key: key, value: ReadBuffer(data: Data([0])))
                    expected = snapshot(box)
                }
                try session { box, table in
                    XCTAssertEqual(snapshot(box), expected)
                    XCTAssertThrowsError(try table.export(resolve: resolve))
                    let events = ids.map { id -> MessageHistoryOperation in
                        let message = MessageId(peerId: PeerId(9), namespace: 0, id: id)
                        return .Remove([(MessageIndex(id: message, timestamp: id), [], 3)])
                    }
                    XCTAssertThrowsError(try table.removeCleared(events, stillStored: { _ in false }))
                    XCTAssertEqual(snapshot(box), expected)
                }
                try session { box, table in
                    XCTAssertEqual(snapshot(box), expected)
                    XCTAssertEqual(try table.inventory().links, 2)
                }
            } catch {
                XCTFail(String(describing: error))
            }
        }
    }

    func testRealValueBoxPreflightConflictAndPortableRoundTrip() {
        let queue = Queue(name: "PersonalTagTableTests")
        let path = NSTemporaryDirectory() + "PersonalTags-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: path) }
        queue.sync {
            guard let box = SqliteValueBox(basePath: path, queue: queue, isTemporary: true, isReadOnly: false, useCaches: true, removeDatabaseOnError: true, encryptionParameters: nil, upgradeProgress: { _ in }, inMemory: true) else { return XCTFail() }
            defer { box.internalClose() }
            box.begin()
            defer { box.commit() }
            let table = PersonalTagArchiveTable(box: box, peer: 9)
            let id = UUID().uuidString.lowercased()
            let source = PersonalTagTransfer(schema: 1, peer: 9, testing: false, tags: [.init(id: id, name: "Заказы")], memberships: [
                .init(tagId: id, messageId: 7, timestamp: 100, threadId: 12),
                .init(tagId: id, messageId: 8, timestamp: 200, threadId: nil)
            ])
            let resolve: PersonalTagArchiveTable.Resolver = { $0 == 7 ? (101, -5) : nil }
            do {
                let payload = try PersonalTagPayload(source)
                let empty = try table.inventory()
                var inspected: [Int32] = []
                XCTAssertThrowsError(try table.prepare(payload, resolve: { value in
                    inspected.append(value)
                    return resolve(value)
                }, allowed: { false }))
                XCTAssertTrue(inspected.isEmpty)
                XCTAssertThrowsError(try table.prepare(payload, resolve: { value in
                    inspected.append(value)
                    return resolve(value)
                }, allowed: { inspected.isEmpty }))
                XCTAssertEqual(inspected, [7])
                XCTAssertEqual(try table.inventory(), empty)
                let preview = try table.prepare(payload, resolve: resolve, allowed: { true })
                XCTAssertEqual(preview.resultingLinks, 1)
                XCTAssertEqual(preview.resultingRevision, empty.revision + 1)
                XCTAssertTrue(preview.withinExportLimit)
                XCTAssertEqual(preview.names, 1)
                XCTAssertEqual(preview.links, 1)
                XCTAssertEqual(preview.unavailable, 1)
                // Changing only an unavailable link would leave the computed
                // writes and counts identical. Confirmation still belongs to
                // the original archive, including its skipped records.
                let changed = try PersonalTagPayload(PersonalTagTransfer(schema: 1, peer: 9, testing: false,
                    tags: source.tags, memberships: [source.memberships[0],
                        .init(tagId: id, messageId: 99, timestamp: 200, threadId: nil)]))
                XCTAssertThrowsError(try table.prepare(changed, resolve: resolve, applying: preview, allowed: { true }))
                var resolved: [Int32] = []
                XCTAssertThrowsError(try table.prepare(payload, resolve: { value in
                    resolved.append(value)
                    return resolve(value)
                }, applying: preview, allowed: { resolved.isEmpty }))
                XCTAssertEqual(resolved, [7])
                XCTAssertEqual(try table.inventory(), empty)
                XCTAssertThrowsError(try table.prepare(payload, resolve: resolve, applying: preview, allowed: { false }))
                XCTAssertThrowsError(try table.prepare(payload, resolve: { _ in (102, nil) }, applying: preview, allowed: { true }))
                XCTAssertEqual(try table.export(resolve: resolve).tagCount, 0)
                _ = try table.prepare(payload, resolve: resolve, applying: preview, allowed: { true })
                let stored = try table.inventory()
                XCTAssertNotEqual(empty, stored)
                XCTAssertEqual(stored.count, 1)
                XCTAssertEqual(stored.links, 1)
                let current = try table.export(resolve: resolve)
                XCTAssertEqual(current.source.tags, source.tags)
                XCTAssertEqual(current.source.memberships, [.init(tagId: id, messageId: 7, timestamp: 101, threadId: -5)])
                XCTAssertEqual(try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(current)), current)
                let updated = try table.export(resolve: { _ in (102, nil) })
                XCTAssertEqual(updated.source.memberships, [.init(tagId: id, messageId: 7, timestamp: 102, threadId: nil)])
                XCTAssertEqual(try table.inventory(), stored)
                XCTAssertEqual(try table.prepare(payload, resolve: resolve, allowed: { true }).links, 0)
                XCTAssertThrowsError(try table.prepare(payload, resolve: resolve, applying: preview, allowed: { true }))
                XCTAssertThrowsError(try PersonalTagArchiveTable(box: box, peer: 10).export(resolve: resolve))
                XCTAssertThrowsError(try table.export(resolve: { _ in nil }))
                XCTAssertNil(try table.removeDeleted([8, -1, 0]))
                XCTAssertThrowsError(try PersonalTagArchiveTable(box: box, peer: 10).removeDeleted([7]))
                XCTAssertEqual(try table.inventory(), stored)
                XCTAssertNotNil(try table.removeDeleted([7, 7]))
                XCTAssertNil(try table.removeDeleted([7]))
                let pruned = try table.inventory()
                XCTAssertEqual(pruned.links, 0)
                XCTAssertEqual(pruned.count, 1)
                XCTAssertEqual(pruned.revision, stored.revision + 1)
                XCTAssertEqual(try table.export(resolve: { _ in nil }).source.tags, source.tags)
                // Reusing the same id and timestamp also verifies reverse and thread index removal.
                let again = try table.prepare(payload, resolve: resolve, allowed: { true })
                _ = try table.prepare(payload, resolve: resolve, applying: again, allowed: { true })
                XCTAssertEqual(try table.export(resolve: resolve), current)
                func removal(_ owner: Int64, namespace: Int32 = 0) -> MessageHistoryOperation {
                    let message = MessageId(peerId: PeerId(owner), namespace: namespace, id: 7)
                    return .Remove([(MessageIndex(id: message, timestamp: 101), [], -5)])
                }
                XCTAssertNil(try table.removeCleared([removal(10), removal(9, namespace: 1)], stillStored: { _ in false }))
                XCTAssertNil(try table.removeCleared([removal(9)], stillStored: { _ in true }))
                XCTAssertEqual(try table.export(resolve: resolve), current)
                let unrelated: [MessageHistoryOperation] = (100 ... 230).map { value in
                    let message = MessageId(peerId: PeerId(9), namespace: 0, id: Int32(value))
                    return .Remove([(MessageIndex(id: message, timestamp: 101), [], nil)])
                }
                var checked: [Int32] = []
                XCTAssertNotNil(try table.removeCleared(unrelated + [removal(9), removal(9)], stillStored: {
                    checked.append($0.id)
                    return false
                }))
                XCTAssertEqual(checked, [7])
                XCTAssertEqual(try table.inventory().links, 0)
                XCTAssertEqual(try table.inventory().count, 1)

                let both: PersonalTagArchiveTable.Resolver = { ($0, nil) }
                let full = try table.prepare(payload, resolve: both, allowed: { true })
                _ = try table.prepare(payload, resolve: both, applying: full, allowed: { true })
                var cursor = PersonalTagExport(matching: try table.inventory())
                XCTAssertNil(try table.exportPage(&cursor, limit: 1, resolve: both, allowed: { true }))
                var stale = cursor
                XCTAssertThrowsError(try table.exportPage(&cursor, limit: 1, resolve: both, allowed: { false }))
                let result = try XCTUnwrap(table.exportPage(&cursor, limit: 1, resolve: both, allowed: { true }))
                XCTAssertEqual(result.source.memberships.map { $0.messageId }, [7, 8])
                XCTAssertThrowsError(try table.exportPage(&cursor, limit: 1, resolve: both, allowed: { true }))
                _ = try table.removeDeleted([7])
                XCTAssertThrowsError(try table.exportPage(&stale, limit: 1, resolve: both, allowed: { true }))
            } catch {
                XCTFail(String(describing: error))
            }
        }
    }
}
