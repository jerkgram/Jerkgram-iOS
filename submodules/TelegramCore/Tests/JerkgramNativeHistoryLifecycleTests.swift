import Foundation
import XCTest
import Postbox
import JerkgramCore
@testable import TelegramCore

final class JerkgramNativeHistoryLifecycleTests: XCTestCase {
    private func id(_ peer: PeerId, _ id: Int32) -> MessageId {
        return MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: id)
    }

    private func row(_ peer: PeerId, _ value: Int32, attribute: GhostBaseMessageAttribute?) -> StoreMessage {
        let attributes: [MessageAttribute] = attribute.map { [$0] } ?? []
        return StoreMessage(id: self.id(peer, value), customStableId: nil, globallyUniqueId: nil,
            groupingKey: nil, threadId: nil, timestamp: value + 100, flags: [.Incoming], tags: [],
            globalTags: [], localTags: [], forwardInfo: nil, authorId: peer,
            text: "current-\(value)", attributes: attributes, media: [])
    }

    private func ghost(generation: String? = nil, observed: Int64? = nil) -> GhostBaseMessageAttribute {
        return GhostBaseMessageAttribute(originalText: "history", editHistoryTexts: [], editHistoryDates: [],
            isDeleted: true, deletedAt: 1, historyGeneration: generation, deletedObservedAtMs: observed)
    }

    func testPagedExplicitClearPreservesCurrentMessagesAndFreshGeneration() throws {
        let fixture = try StateSyncFixture(name: "jg-native-history-clear")
        let peer = StateSyncFixture.userPeerId(710)
        fixture.seedPeers([StateSyncFixture.makeUser(id: peer, accessHash: 1, firstName: "Synthetic")])
        let previousEdit = GhostBaseMessageAttribute(originalText: "old", editHistoryTexts: ["old"],
            editHistoryDates: ["2"], isDeleted: false, deletedAt: 0)
        let generation = UUID().uuidString
        _ = fixture.transaction { transaction in
            var rows = (1...130).map { self.row(peer, Int32($0), attribute: nil) }
            rows.append(self.row(peer, 131, attribute: self.ghost()))
            rows.append(self.row(peer, 132, attribute: previousEdit))
            rows.append(self.row(peer, 133, attribute: self.ghost(generation: generation, observed: 99)))
            _ = transaction.addMessages(rows, location: .Random)
        }
        let page1 = try XCTUnwrap(fixture.transaction { transaction in
            return (next: jerkgramClearNativeMessageHistoryPage(transaction: transaction, after: nil, generation: generation), ok: true)
        })
        XCTAssertNotNil(page1.next)
        _ = fixture.transaction { transaction in
            _ = jerkgramClearNativeMessageHistoryPage(transaction: transaction, after: page1.next, generation: generation)
        }
        XCTAssertNil(fixture.message(self.id(peer, 131)))
        let current = try XCTUnwrap(fixture.message(self.id(peer, 132)))
        XCTAssertEqual(current.text, "current-132")
        XCTAssertFalse(current.attributes.contains(where: { $0 is GhostBaseMessageAttribute }))
        XCTAssertNotNil(fixture.message(self.id(peer, 133)))
        for value in [1, 64, 128, 130] {
            XCTAssertEqual(fixture.message(self.id(peer, Int32(value)))?.text, "current-\(value)")
        }
    }

    func testKnownObservationOnlyExpiryAndIndexScope() throws {
        let now: Int64 = 10 * 86_400_000
        let legacy = self.ghost()
        if case .unchanged = jerkgramNativeHistoryExpiry(legacy, duration: .days7, nowMs: now) {} else {
            XCTFail("Legacy deletedAt is not an observed timestamp")
        }
        let old = self.ghost(observed: 1)
        if case .removeRetainedRow = jerkgramNativeHistoryExpiry(old, duration: .days7, nowMs: now, currentText: "history", currentEntities: []) {} else {
            XCTFail("Reliable expired retained row must be removed")
        }
        if case .unchanged = jerkgramNativeHistoryExpiry(old, duration: .disabled, nowMs: now) {} else {
            XCTFail("Disabled does not silently erase")
        }
        let mixed = GhostBaseMessageAttribute(originalText: "unknown-old", editHistoryTexts: ["unknown-old"],
            editHistoryDates: ["1"], isDeleted: true, deletedAt: 1, deletedObservedAtMs: 1)
        if case .unchanged = jerkgramNativeHistoryExpiry(mixed, duration: .days7, nowMs: now, currentText: "later") {} else {
            XCTFail("Expiring deletion must not erase undated legacy edits")
        }
        let misaligned = GhostBaseMessageAttribute(originalText: "same", editHistoryTexts: [], editHistoryDates: ["1"],
            isDeleted: true, deletedAt: 1, deletedObservedAtMs: 1)
        if case .unchanged = jerkgramNativeHistoryExpiry(misaligned, duration: .days7, nowMs: now, currentText: "same", currentEntities: []) {} else {
            XCTFail("Empty text array is not proof that other legacy arrays are empty")
        }
        let initial = GhostBaseMessageAttribute(originalText: "old", editHistoryTexts: [], editHistoryDates: [],
            isDeleted: false, deletedAt: 0, originalObservedAtMs: 1)
        let updated = initial.withAddedEditVersion(text: "old", date: 1, observedAtMs: 1)
            .withAddedEditVersion(text: "new", date: 2, observedAtMs: now)
        if case let .replaceAttribute(replacement) = jerkgramNativeHistoryExpiry(updated, duration: .days7, nowMs: now) {
            XCTAssertEqual(replacement?.editHistoryTexts, ["new"])
            XCTAssertEqual(replacement?.originalText, "new")
            XCTAssertEqual(replacement?.editObservedAtMs, [now])
        } else { XCTFail("Expected aligned known version expiry") }
    }
}
