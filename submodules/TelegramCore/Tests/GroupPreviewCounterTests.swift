import Dispatch
import Foundation
import XCTest
import Postbox
import SwiftSignalKit
@testable import TelegramCore

final class GroupPreviewCounterTests: XCTestCase {
    func testFolderLinkEligibilityRequiresAnExplicitCloudFolder() {
        var data = ChatListFilterData(isShared: false, hasSharedLinks: false, categories: [], excludeMuted: false, excludeRead: false, excludeArchived: false, includePeers: ChatListFilterIncludePeers(), excludePeers: [], color: nil)
        func folder(_ id: Int32) -> ChatListFilter {
            return .filter(id: id, title: ChatFolderTitle(text: "Folder", entities: [], enableAnimations: true), emoticon: nil, data: data)
        }
        XCTAssertFalse(ChatListFilter.allChats.canShareFolderLink)
        XCTAssertFalse(folder(2).canShareFolderLink)
        XCTAssertTrue(data.addIncludePeer(peerId: PeerId(Int64(42))))
        XCTAssertFalse(folder(-2).canShareFolderLink)
        XCTAssertTrue(folder(2).canShareFolderLink)
        data.isShared = true
        data.hasSharedLinks = true
        XCTAssertTrue(folder(2).canShareFolderLink)
        XCTAssertFalse(folder(-2).canShareFolderLink)
        data.excludeRead = true
        XCTAssertFalse(folder(2).canShareFolderLink)
        data.excludeRead = false
        data.excludePeers = [PeerId(Int64(43))]
        XCTAssertFalse(folder(2).canShareFolderLink)
    }

    func testUnreadAuthorsAreIndependentOfTheLastSenderAndUnknownStatuses() {
        let first = PeerId(Int64(1))
        let next = PeerId(Int64(2))
        let counts = [first: 3, next: 1]
        XCTAssertEqual(EnginePeerReadCounters.hiddenGroupCount(counts, blocked: []), 0)
        XCTAssertEqual(EnginePeerReadCounters.hiddenGroupCount(counts, blocked: [first]), 3)
        XCTAssertEqual(EnginePeerReadCounters.hiddenGroupCount(counts, blocked: [next]), 1)
        XCTAssertEqual(EnginePeerReadCounters.hiddenGroupCount(counts, blocked: [first, next]), 4)
        XCTAssertEqual(EnginePeerReadCounters.hiddenGroupCount([first: Int.max, next: 1], blocked: [first, next]), 512)
    }

    func testProjectionKeepsOtherNamespacesAndManualUnread() {
        let local = PeerReadState.idBased(maxIncomingReadId: 1, maxOutgoingReadId: 2, maxKnownId: 3, count: 7, markedUnread: false)
        let cloud = PeerReadState.idBased(maxIncomingReadId: 4, maxOutgoingReadId: 5, maxKnownId: 6, count: 2, markedUnread: true)
        let original = EnginePeerReadCounters(state: CombinedPeerReadState(states: [(Namespaces.Message.Local, local), (Namespaces.Message.Cloud, cloud)]), isMuted: true)
        let result = original.displayingHiddenGroupMessages(Int.max)
        XCTAssertEqual(result.count, 7)
        XCTAssertTrue(result.isMuted)
        XCTAssertTrue(result.markedUnread)
        XCTAssertEqual(result._asReadCounters()?.states.first?.1, local)
        XCTAssertEqual(result._asReadCounters()?.states.last?.1, .idBased(maxIncomingReadId: 4, maxOutgoingReadId: 5, maxKnownId: 6, count: 0, markedUnread: true))
        XCTAssertEqual(original.count, 9)
    }

    func testIndexedProjectionDoesNotAdvanceReadFrontier() {
        let incoming = MessageIndex.absoluteLowerBound()
        let outgoing = MessageIndex.absoluteUpperBound()
        let state = PeerReadState.indexBased(maxIncomingReadIndex: incoming, maxOutgoingReadIndex: outgoing, count: 3, markedUnread: false)
        let original = EnginePeerReadCounters(state: CombinedPeerReadState(states: [(Namespaces.Message.Cloud, state)]), isMuted: false)
        XCTAssertEqual(original.displayingHiddenGroupMessages(0), original)
        let result = original.displayingHiddenGroupMessages(1)
        XCTAssertEqual(result._asReadCounters()?.states.first?.1, .indexBased(maxIncomingReadIndex: incoming, maxOutgoingReadIndex: outgoing, count: 2, markedUnread: false))
        XCTAssertEqual(original.count, 3)
    }

    func testPreviousPreviewOnlyOrdersUnpinnedRowsOfTheSamePeer() {
        typealias Index = EngineChatList.Item.Index
        func message(_ peer: Int64, _ id: Int32) -> MessageIndex {
            return MessageIndex(id: MessageId(peerId: PeerId(peer), namespace: Namespaces.Message.Cloud, id: id), timestamp: id)
        }
        let top = message(5, 20)
        let previous = message(5, 10)
        let anchor = Index.chatList(ChatListIndex(pinningIndex: nil, messageIndex: top))
        let pinned = Index.chatList(ChatListIndex(pinningIndex: 0, messageIndex: top))
        let other = Index.chatList(ChatListIndex(pinningIndex: nil, messageIndex: message(7, 15)))
        XCTAssertNil(pinned.previewOrder(for: previous))
        XCTAssertNil(anchor.previewOrder(for: top))
        XCTAssertNil(anchor.previewOrder(for: message(7, 10)))
        XCTAssertLessThan(anchor.previewOrder(for: previous) ?? anchor, other)
        XCTAssertLessThan(other, anchor)
    }
}

// Verify the two Postbox contracts used by the page. The host checks both
// page subscriptions and the resulting display and accessibility branches.
final class GroupPreviewPostboxTests: XCTestCase {
    private func peerId(_ namespace: PeerId.Namespace, _ number: Int64) -> PeerId {
        return PeerId(namespace: namespace, id: PeerId.Id._internalFromInt64Value(number))
    }

    func testArchiveTopFollowsArchiveMembership() throws {
        try self.withFoundationPostbox { postbox in
            let author = self.peerId(Namespaces.Peer.CloudUser, 30)
            let account = self.peerId(Namespaces.Peer.CloudUser, 31)
            let first = self.peerId(Namespaces.Peer.CloudGroup, 40)
            let second = self.peerId(Namespaces.Peer.CloudGroup, 41)
            let user = TelegramUser(id: author, accessHash: nil, firstName: "B", lastName: nil, username: nil, phone: nil, photo: [],
                botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil,
                backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
            try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                for groupId in [PeerGroupId.root, Namespaces.PeerGroup.archive] {
                    for hole in transaction.allChatListHoles(groupId: groupId) {
                        transaction.replaceChatListHole(groupId: groupId, index: hole.index, hole: nil)
                    }
                }
                updatePeersCustom(transaction: transaction, peers: [user]) { _, updated in updated }
            })
            func add(_ id: PeerId) throws {
                let group = TelegramGroup(id: id, title: "Archive", photo: [], participantCount: 2, role: .member, membership: .Member,
                    flags: [], defaultBannedRights: nil, migrationReference: nil, creationDate: 0, version: 0)
                try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                    updatePeersCustom(transaction: transaction, peers: [group]) { _, updated in updated }
                    transaction.updatePeerChatListInclusion(id, inclusion: .ifHasMessagesOrOneOf(groupId: Namespaces.PeerGroup.archive, pinningIndex: nil, minTimestamp: nil))
                    _ = transaction.addMessages([Int32(1), 2].map { number in
                        StoreMessage(id: MessageId(peerId: id, namespace: Namespaces.Message.Cloud, id: number), customStableId: nil,
                            globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: 100 + number, flags: [.Incoming],
                            tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: author,
                            text: number == 1 ? "A" : "B", attributes: [], media: [])
                    }, location: .UpperHistoryBlock)
                })
            }
            func archive() throws -> EngineChatList.GroupItem {
                let view = try self.firstFoundationValue(postbox.tailChatListView(groupId: .root, count: 50, summaryComponents: ChatListEntrySummaryComponents()) |> map { $0.0 })
                let list = EngineChatList(view, accountPeerId: account)
                XCTAssertTrue(list.items.isEmpty)
                XCTAssertFalse(list.hasLater)
                return try XCTUnwrap(list.groupItems.first { $0.id == .archive })
            }
            try add(first)
            let single = try archive()
            XCTAssertEqual(single.items.map { $0.peer.peerId }, [first])
            XCTAssertEqual(single.topMessage?.author?.id, author)
            XCTAssertEqual(single.topMessage?.id.peerId, first)
            XCTAssertEqual(single.topMessage?.text, "B")
            try add(second)
            let multiple = try archive()
            XCTAssertEqual(Set(multiple.items.map { $0.peer.peerId }), [first, second])
            XCTAssertNil(multiple.topMessage)
        }
    }

    func testArchiveAuthorWatchWithoutHistory() throws {
        try self.withFoundationPostbox { postbox in
            let author = self.peerId(Namespaces.Peer.CloudUser, 30)
            let other = self.peerId(Namespaces.Peer.CloudUser, 31)
            let changes = Atomic<[Set<PeerId>]>(value: [])
            let observer = try self.firstFoundationValue(postbox.transaction { transaction -> Disposable in
                XCTAssertNil(transaction.getPeerCachedData(peerId: author))
                return transaction.observeHistoryChanges(peerIds: [], cachedPeerIds: [author]) { changed in
                    _ = changes.modify { $0 + [changed] }
                }
            })
            defer { observer.dispose() }
            func setBlocked(_ id: PeerId, _ blocked: Bool) throws {
                try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                    transaction.updatePeerCachedData(peerIds: [id]) { _, current in
                        return ((current as? CachedUserData) ?? CachedUserData()).withUpdatedIsBlocked(blocked)
                    }
                })
            }
            try setBlocked(other, true)
            XCTAssertTrue(changes.with { $0.isEmpty })
            for expected in [true, false, true, false] {
                try setBlocked(author, expected)
                let blocked = try self.firstFoundationValue(postbox.transaction { ($0.getPeerCachedData(peerId: author) as? CachedUserData)?.isBlocked == true })
                XCTAssertEqual(blocked, expected)
            }
            XCTAssertEqual(changes.with { $0 }, [[], [], [], []])
            observer.dispose()
            try setBlocked(author, true)
            XCTAssertEqual(changes.with { $0.count }, 4)
            try self.measureCachedAuthors(postbox)
        }
    }

    // Raw nanoseconds on the executing Apple host. The fixture has just seeded
    // these rows. No timing threshold and no claim that these are cold reads.
    private func measureCachedAuthors(_ postbox: Postbox) throws {
        let ids = (100 ..< 160).map { self.peerId(Namespaces.Peer.CloudUser, Int64($0)) }
        try self.firstFoundationValue(postbox.transaction { transaction -> Void in
            transaction.updatePeerCachedData(peerIds: Set(ids)) { _, _ in CachedUserData().withUpdatedIsBlocked(true) }
        })
        for count in [1, 10, 60, 60, 10, 1] {
            let start = DispatchTime.now().uptimeNanoseconds
            let sample = try self.firstFoundationValue(postbox.transaction { transaction -> (Int, UInt64, UInt64) in
                let entered = DispatchTime.now().uptimeNanoseconds
                var blocked = 0
                for author in ids.prefix(count) {
                    if (transaction.getPeerCachedData(peerId: author) as? CachedUserData)?.isBlocked == true {
                        blocked += 1
                    }
                }
                return (blocked, entered - start, DispatchTime.now().uptimeNanoseconds - entered)
            })
            XCTAssertEqual(sample.0, count)
            FileHandle.standardError.write(Data("archive cachedAuthors=\(count) submitToEntryNs=\(sample.1) activeReadNs=\(sample.2)\n".utf8))
        }
    }
}
