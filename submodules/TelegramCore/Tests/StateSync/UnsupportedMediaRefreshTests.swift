import MtProtoKit
import Postbox
@testable import TelegramCore
import XCTest

final class UnsupportedMediaRefreshTests: XCTestCase {
    func testOnlyFailedUnsupportedRowsReopenOnANewDisplay() {
        let peer = StateSyncFixture.userPeerId(500)
        let media = MessageAndThreadId(messageId: MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1), threadId: nil)
        let other = MessageAndThreadId(messageId: MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2), threadId: nil)
        let displayed: Set<MessageAndThreadId> = [media, other]
        var state = UnsupportedMediaRefreshState()
        XCTAssertEqual(Set(state.begin(displayed, now: 0)), displayed)
        XCTAssertTrue(state.begin(displayed, now: 36001).isEmpty, "A pending request must survive cleanup")

        state.finish([media.messageId, other.messageId], threadId: nil, retry: [media.messageId], now: 36001)
        XCTAssertTrue(state.begin(displayed, now: 36060).isEmpty)
        XCTAssertEqual(state.begin(displayed, now: 36061), [media])
        state.finish([media.messageId], threadId: nil, retry: [], now: 36062)
        XCTAssertTrue(state.begin(displayed, now: 72000).isEmpty)
        XCTAssertEqual(state.begin(displayed, now: 72001), [other])
        XCTAssertEqual(state.begin(displayed, now: 72062), [media])
    }

    func testDefiniteAnswersAndFloodWaitKeepTheLongInterval() {
        func canRetry(_ code: Int32, _ text: String) -> Bool {
            return UnsupportedMediaRefreshState.canRetrySoon(MTRpcError(errorCode: code, errorDescription: text))
        }
        XCTAssertTrue(canRetry(-500, "ENGINE_SWITCHED"))
        XCTAssertTrue(canRetry(503, "SERVICE_UNAVAILABLE"))
        XCTAssertFalse(canRetry(400, "ACCOUNT_REMOVED"))
        XCTAssertFalse(canRetry(500, "CHANNEL_PRIVATE"))
        XCTAssertFalse(canRetry(500, "TL_VERIFICATION_ERROR"))
        XCTAssertFalse(canRetry(420, "FLOOD_WAIT_120"))
        XCTAssertFalse(canRetry(500, "FLOOD_PREMIUM_WAIT_900"))
    }

    func testEmptyCompletionReleasesOnlyTheMatchingThread() {
        let id = MessageId(peerId: StateSyncFixture.userPeerId(500), namespace: Namespaces.Message.Cloud, id: 1)
        let first = MessageAndThreadId(messageId: id, threadId: 7)
        let second = MessageAndThreadId(messageId: id, threadId: 8)
        let displayed: Set<MessageAndThreadId> = [first, second]
        var state = UnsupportedMediaRefreshState()
        XCTAssertEqual(Set(state.begin(displayed, now: 0)), displayed)
        state.finish([id], threadId: 7, retry: nil, now: 1)
        XCTAssertEqual(state.begin(displayed, now: 2), [first])
        state.finish([id], threadId: 7, retry: [id], now: 3)
        state.finish([id], threadId: 8, retry: [], now: 3)
        XCTAssertTrue(state.begin(displayed, now: 62).isEmpty)
        XCTAssertEqual(state.begin(displayed, now: 63), [first])
    }
}
