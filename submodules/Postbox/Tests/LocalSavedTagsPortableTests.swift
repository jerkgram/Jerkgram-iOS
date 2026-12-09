import Foundation
import XCTest
@testable import Postbox

final class LocalSavedTagsPortableTests: XCTestCase {
    func testDeferredMembershipRetryAndOwnerBoundImport() throws {
        let fixture = PostboxFixture(name: "LocalSavedTagsPortableTests")
        defer { fixture.close() }
        let owner = MessageHistoryTableFixture.peerId(100)
        let other = MessageHistoryTableFixture.peerId(101)
        let id = UUID().uuidString.lowercased()
        let snapshot = LocalSavedTagsPortableSnapshot(peer: owner.toInt64(), testing: false,
            tags: [.init(id: id, name: "Synthetic label")],
            memberships: [.init(tagId: id, messageId: 1, timestamp: 999, threadId: nil)])
        let blocked = try XCTUnwrap(fixture.transaction {
            $0.importLocalSavedTags(selfPeerId: other, testing: false, snapshot: snapshot, stillAuthorized: { true })
        })
        XCTAssertThrowsError(try blocked.get())
        let partial = try XCTUnwrap(fixture.transaction {
            $0.importLocalSavedTags(selfPeerId: owner, testing: false, snapshot: snapshot, stillAuthorized: { true })
        }).get()
        XCTAssertEqual(partial.createdTags, 1)
        XCTAssertEqual(partial.deferredMemberships, 1)
        fixture.reopen()
        let stored = MessageHistoryTableFixture.storeMessage(id: MessageId(peerId: owner, namespace: 0, id: 1), timestamp: 23, text: "synthetic")
        _ = fixture.transaction { $0.addMessages([stored], location: .Random) }
        let cancelled = try XCTUnwrap(fixture.transaction {
            $0.importLocalSavedTags(selfPeerId: owner, testing: false, snapshot: snapshot, stillAuthorized: { false })
        })
        XCTAssertThrowsError(try cancelled.get())
        let imported = try XCTUnwrap(fixture.transaction {
            $0.importLocalSavedTags(selfPeerId: owner, testing: false, snapshot: snapshot, stillAuthorized: { true })
        }).get()
        XCTAssertEqual(imported.createdTags, 0)
        XCTAssertEqual(imported.addedMemberships, 1)
        XCTAssertEqual(imported.deferredMemberships, 0)
        let exported = try XCTUnwrap(fixture.transaction { $0.exportLocalSavedTags(selfPeerId: owner, testing: false) }).get()
        XCTAssertEqual(exported.memberships.first?.timestamp, 23) // destination metadata, not source claim
        let repeatImport = try XCTUnwrap(fixture.transaction {
            $0.importLocalSavedTags(selfPeerId: owner, testing: false, snapshot: snapshot, stillAuthorized: { true })
        }).get()
        XCTAssertEqual(repeatImport.revision, imported.revision)
        XCTAssertEqual(repeatImport.existingMemberships, 1)
    }
}
