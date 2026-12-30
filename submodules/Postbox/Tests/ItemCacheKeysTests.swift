import Foundation
import XCTest
import SwiftSignalKit
@testable import Postbox

final class ItemCacheKeysTests: XCTestCase {
    func testExclusivePagesAndOwnedCursorSurviveMutation() {
        let queue = Queue(name: "ItemCacheKeysTests")
        let path = NSTemporaryDirectory() + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: path) }
        queue.sync {
            guard let box = SqliteValueBox(basePath: path, queue: queue, isTemporary: true, isReadOnly: false, useCaches: true, removeDatabaseOnError: true, encryptionParameters: nil, upgradeProgress: { _ in }, inMemory: true) else {
                XCTFail("Missing temporary database")
                return
            }
            defer { box.internalClose() }
            let table = ItemCacheTable(valueBox: box, table: ItemCacheTable.tableSpec(51), useCaches: true)
            let meta = ItemCacheMetaTable(valueBox: box, table: ItemCacheMetaTable.tableSpec(52), useCaches: true)
            func item(_ collection: Int8, _ number: UInt8) -> ItemCacheEntryId {
                let key = ValueBoxKey(length: 1)
                key.setUInt8(0, value: number)
                return ItemCacheEntryId(collectionId: collection, key: key)
            }
            let payload = CodableEntry(data: Data([255]))
            for number in (UInt8(0)...130).reversed() {
                table.put(id: item(-1, number), entry: payload, metaTable: meta)
            }
            table.put(id: item(-2, 128), entry: payload, metaTable: meta)
            XCTAssertTrue(table.keys(collectionId: -1, after: nil, limit: 0).isEmpty)
            let page = table.keys(collectionId: -1, after: nil, limit: Int.max)
            XCTAssertEqual(page.map { $0.getUInt8(0) }, Array(UInt8(0)...127))
            table.remove(id: item(-1, 127), metaTable: meta)
            let tail = table.keys(collectionId: -1, after: page.last, limit: 3)
            XCTAssertEqual(tail.map { $0.getUInt8(0) }, [128, 129, 130])
            XCTAssertTrue(table.keys(collectionId: -1, after: tail.last, limit: 1).isEmpty)
            XCTAssertEqual(page.first?.getUInt8(0), 0)
            XCTAssertEqual(page.last?.getUInt8(0), 127)
        }
    }

    func testCachePageCannotReadThroughACompletedTransaction() throws {
        let fixture = PostboxFixture(name: "ItemCachePageLifetime")
        defer { fixture.close() }
        let transaction = try XCTUnwrap(fixture.transaction { transaction -> Transaction in
            let key = ValueBoxKey(length: 1)
            key.setUInt8(0, value: 42)
            transaction.putItemCacheEntry(id: ItemCacheEntryId(collectionId: 12, key: key), entry: CodableEntry(data: Data([7])))
            XCTAssertEqual(transaction.itemCacheKeys(collectionId: 12, after: nil, limit: 1), [key])
            return transaction
        })
        fixture.transaction { current in
            XCTAssertTrue(transaction.itemCacheKeys(collectionId: 12, after: nil, limit: 1).isEmpty)
            XCTAssertEqual(current.itemCacheKeys(collectionId: 12, after: nil, limit: 1).first?.getUInt8(0), 42)
        }
    }

    func testHistoryWatchStartsAtTheReadAndEndsOnDispose() throws {
        let fixture = PostboxFixture(name: "GroupPreviewHistoryWatch")
        defer { fixture.close() }
        let group = MessageHistoryTableFixture.peerId(10)
        let author = MessageHistoryTableFixture.peerId(11)
        let id = MessageId(peerId: group, namespace: PostboxFixture.messageNamespace, id: 1)
        let events = Atomic(value: [Set<PeerId>]())
        let observer = try XCTUnwrap(fixture.transaction { transaction -> Disposable in
            XCTAssertNil(transaction.getMessage(id))
            let watch = transaction.observeHistoryChanges(peerIds: [group], cachedPeerIds: [author]) { changed in
                _ = events.modify { $0 + [changed] }
            }
            // The commit itself may change the observed data.
            _ = transaction.addMessages([MessageHistoryTableFixture.storeMessage(id: id, timestamp: 10)], location: .Random)
            return watch
        })
        XCTAssertEqual(events.with { $0 }, [[group]])
        fixture.transaction { transaction in
            transaction.updatePeerCachedData(peerIds: [author]) { _, _ in FixtureCachedPeerData(peerIds: []) }
        }
        XCTAssertEqual(events.with { $0 }, [[group], []])
        observer.dispose()
        fixture.transaction { transaction in
            transaction.removeHole(peerId: group, threadId: nil, namespace: PostboxFixture.messageNamespace, space: .everywhere, range: 1...9)
            transaction.updatePeerCachedData(peerIds: [author]) { _, _ in FixtureCachedPeerData(peerIds: [group]) }
        }
        XCTAssertEqual(events.with { $0 }, [[group], []])
    }

    func testVisibleHistoryInvalidationOnlyTracksParticipatingPeers() throws {
        let a = PeerId(Int64(11))
        let b = PeerId(Int64(12))
        let c = PeerId(Int64(13))
        let tracked = MutableHistoryInvalidationView([a, b])
        let first = try XCTUnwrap(tracked.immutableView() as? HistoryInvalidationView)
        XCTAssertEqual(first.changed, [a, b])
        XCTAssertFalse(tracked.update(messages: [c: [.Remove([])]], holes: [:]))
        let gap = MessageHistoryIndexHoleOperationKey(peerId: b, namespace: 0, threadId: nil, space: .everywhere)
        XCTAssertTrue(tracked.update(messages: [:], holes: [gap: [.remove(1...10)]]))
        XCTAssertEqual(tracked.changed, [b])
        XCTAssertTrue(tracked.update(messages: [a: [.Remove([])]], holes: [:]))
        XCTAssertEqual(tracked.changed, [a])
        XCTAssertEqual(first.changed, [a, b])
        XCTAssertFalse(tracked.update(messages: [:], holes: [:]))
        XCTAssertTrue(tracked.changed.isEmpty)
        let authors = MutableHistoryInvalidationView([], cachedPeerIds: [b, c])
        XCTAssertFalse(authors.update(messages: [b: [.Remove([])]], holes: [gap: [.remove(1...10)]]))
        XCTAssertFalse(authors.observesCachedData([a]))
        XCTAssertFalse(tracked.observesCachedData([a, b, c]))
        XCTAssertTrue(authors.observesCachedData([a, c]))
        XCTAssertTrue(authors.changed.isEmpty)
        let keys: Set<PostboxViewKey> = [
            .historyInvalidation(peerIds: [a, b]), .historyInvalidation(peerIds: [b, a]),
            .historyInvalidation(peerIds: [c]), .historyInvalidation(peerIds: [], cachedPeerIds: [c]),
            .historyInvalidation(peerIds: [c], cachedPeerIds: [b])
        ]
        XCTAssertEqual(keys.count, 4)
    }
}
