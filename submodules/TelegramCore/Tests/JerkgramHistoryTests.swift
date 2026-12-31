import Foundation
import Postbox
import XCTest
@testable import TelegramCore

final class JerkgramHistoryTests: XCTestCase {
    // SQLCipher checks every ancestor with SQLITE_OPEN_NOFOLLOW. Only
    // canonicalize the system-provided temporary root, before creating any
    // account files. Never resolve a link supplied inside an account.
    private func makeProfileDirectory() throws -> URL {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        let base = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        return base
    }

    func testObserverImportRollsBackOnCancellationAndReopensWithoutDuplicatingOrigins() throws {
        typealias Row = JerkgramProfileArchiveRow
        let base = try self.makeProfileDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let owner = JerkgramLegacyProfileHistoryLifecycle.shared
        let instance = UUID()
        let peer = Int64.random(in: 1_000_000_000_000...2_000_000_000_000)
        let registration = try XCTUnwrap(owner.register(instance: instance, accountPeerId: peer, recordId: -17, testingEnvironment: false))
        let key = JerkgramProfileClearReceipt.key(registration)
        guard UserDefaults.standard.object(forKey: key) == nil else { return XCTFail("Occupied synthetic account") }
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            XCTAssertTrue(UserDefaults.standard.synchronize())
        }
        defer { owner.unregister(instance: instance) }
        func store() -> JerkgramProfileArchiveStore {
            return JerkgramProfileArchiveStore(base: base.path, peer: peer, key: Data(repeating: 88, count: 32),
                instance: instance, record: -17)
        }
        let watched = Row(table: "watched", identity: "watch", values: [.integer(8), .integer(10), .bytes(Data())])
        func event(_ source: String, _ text: String) -> Row {
            return Row(table: "events", identity: source, values: [
                .integer(1), .integer(8), .integer(10), .text("snapshot"), .text("user"),
                .bytes(Data(text.utf8)), .bytes(Data()), .null, .null, .null
            ])
        }
        func read() throws -> [Row] {
            var rows: [Row] = []
            try store().export(allowed: { true }) { rows.append($0) }
            return rows
        }
        let first = event("one", "a")
        let second = event("two", "b")
        for _ in 0..<2 {
            try store().restore(allowed: { true }) { append in
                try append(watched)
                try append(first)
            }
        }

        func clear(_ review: JerkgramProfileArchiveStore.Review) throws {
            guard let boundary = owner.beginClear(replacing: review.token) else { throw JerkgramProfileArchiveStore.Failure.interrupted }
            defer { owner.finishClear(boundary) }
            let id = UUID().uuidString
            try store().clear(review, during: boundary, allowed: { true }) {
                try JerkgramProfileClearReceipt(id: id, pending: true).write(boundary)
            }
            // Stop after SQL committed, before the Defaults acknowledgement.
            XCTAssertEqual(try JerkgramProfileClearReceipt.read(boundary)?.pending, true)
        }
        let alias = base.appendingPathComponent("account-link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: base)
        let linked = JerkgramProfileArchiveStore(base: alias.path, peer: peer, key: Data(repeating: 88, count: 32),
            instance: instance, record: -17)
        XCTAssertThrowsError(try linked.export(allowed: { true }) { _ in XCTFail("Read through account link") })
        let reviewed = try XCTUnwrap(store().review())
        var permitted = true
        XCTAssertThrowsError(try store().restore(allowed: { permitted }) { append in
            try append(second)
            permitted = false
        })
        XCTAssertThrowsError(try store().restore(allowed: { true }) { append in
            try append(second)
            try append(event("one", "different"))
        })
        XCTAssertEqual(try read().dropFirst(), [first])
        try store().restore(allowed: { true }) { try $0(second) }
        XCTAssertThrowsError(try clear(reviewed))
        XCTAssertEqual(try read().dropFirst(), [first, second])
        let updated = try XCTUnwrap(store().review())
        try clear(updated)
        XCTAssertThrowsError(try read())
        let restarting = try XCTUnwrap(owner.token(instance: instance, accountPeerId: peer))
        try jerkgramResumeProfileClear(store(), token: restarting)
        XCTAssertEqual(try JerkgramProfileClearReceipt.read(restarting)?.pending, false)
        XCTAssertEqual(try read().map(\.values), [watched.values])
        owner.unregister(instance: instance)
        XCTAssertThrowsError(try read())
    }

    func testObserverMigratesOnlyOwnedDefaultsPreservingUnknownTimesAndRepetitions() throws {
        let base = try self.makeProfileDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let manager = JerkgramLegacyProfileHistoryLifecycle.shared
        let instance = UUID()
        let account = Int64.random(in: 10000000...90000000)
        let db = JerkgramProfileArchiveStore(base: base.path, peer: account, key: Data(repeating: 72, count: 32),
                                             instance: instance, record: -137)
        let token = try XCTUnwrap(manager.register(instance: instance, accountPeerId: account, recordId: -137,
                                                   testingEnvironment: false))
        defer { manager.unregister(instance: instance) }
        let profile = "jerkgram.ProfileHistory.V11G.\(account).10"
        let gift = "jerkgram.GiftHistory1.\(account).10"
        let record: [String: Any] = ["observedAt": 18, "about": "до", "future": true]
        let bytes = try JSONSerialization.data(withJSONObject: ["events": [record, record], "current": record])
        let unknown = try JSONSerialization.data(withJSONObject: [["date": 5]])
        let values = [profile: bytes, gift: unknown, "jerkgram.GiftHistory1.\(account + 1).10": unknown,
                      "jerkgram.testing.GiftHistory1.\(account).10": unknown]
        for _ in 0..<2 {
            try db.refreshForExport(values, token: token, allowed: { true })
        }
        func read() throws -> [JerkgramProfileArchiveRow] {
            var rows = [JerkgramProfileArchiveRow]()
            try db.export(allowed: { true }) { rows.append($0) }
            return rows
        }
        let before = try read()
        XCTAssertEqual(before.map(\.table), ["legacy_sources", "legacy_sources", "events", "events"])
        XCTAssertEqual(before.first?.values[5], .text("legacy-observation-time-unknown"))
        let events = before.filter { $0.table == "events" }
        XCTAssertEqual(events.map { $0.values[2] }, [.integer(18000), .integer(18000)])
        XCTAssertEqual(events.map { $0.values[8] }, [.integer(0), .integer(1)])
        XCTAssertEqual(Set(events.compactMap(\.legacySourceIdentity)), Set(before.filter { $0.values[2] == .text(profile) }.map(\.identity)))
        XCTAssertThrowsError(try db.refreshForExport([profile: Data()], token: token, allowed: { false }))
        XCTAssertEqual(try read(), before)
        manager.unregister(instance: instance)
        XCTAssertThrowsError(try db.refreshForExport(values, token: token, allowed: { true }))
    }

    func testStoredBotDialogKeepsArchivePinAndReadsAcrossPersistedHistoryHoles() throws {
        let peer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(8303240))
        let cloud = Namespaces.Message.Cloud
        func id(_ value: Int32) -> MessageId { MessageId(peerId: peer, namespace: cloud, id: value) }
        func message(_ value: Int32) -> StoreMessage {
            StoreMessage(id: id(value), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                timestamp: 100 + value, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: peer, text: "local", attributes: [], media: [])
        }
        try self.withFoundationPostbox { box in
            let archive = PeerChatListInclusion.ifHasMessagesOrOneOf(groupId: Namespaces.PeerGroup.archive,
                                                                      pinningIndex: 2, minTimestamp: 81)
            let holes = try self.firstFoundationValue(box.transaction { transaction -> IndexSet in
                let user = TelegramUser(id: peer, accessHash: nil, firstName: "Local", lastName: nil, username: nil,
                    phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                    storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                    subscriberCount: nil, verificationIconFileId: nil)
                updatePeersCustom(transaction: transaction, peers: [user], update: { _, effective in effective })
                transaction.updatePeerChatListInclusion(peer, inclusion: .notIncluded)
                jerkgramIncludeStoredBotDialogs([message(9)], transaction: transaction)
                XCTAssertEqual(transaction.getPeerChatListInclusion(peer), .notIncluded)
                _ = transaction.addMessages([message(10), message(20)], location: .Random)
                jerkgramIncludeStoredBotDialogs([message(9), message(10), message(20)], transaction: transaction)
                XCTAssertEqual(transaction.getPeerChatListInclusion(peer),
                               .ifHasMessagesOrOneOf(groupId: .root, pinningIndex: nil, minTimestamp: nil))
                transaction.updatePeerChatListInclusion(peer, inclusion: archive)
                jerkgramIncludeStoredBotDialogs([message(20)], transaction: transaction)
                XCTAssertEqual(transaction.getPeerChatListInclusion(peer), archive)
                transaction.addHole(peerId: peer, threadId: nil, namespace: cloud, space: .everywhere, range: 11...19)
                return transaction.getHoles(peerId: peer, namespace: cloud)
            })
            XCTAssertTrue(holes.contains(15))
            for anchor: HistoryViewInputAnchor in [.upperBound, .lowerBound, .unread, .message(id(10)), .message(id(15))] {
                let (view, _, _) = try self.firstFoundationValue(box.aroundMessageHistoryViewForLocation(
                    .peer(peerId: peer, threadId: nil), anchor: anchor, ignoreMessagesInTimestampRange: nil, ignoreMessageIds: [],
                    count: 20, fixedCombinedReadStates: nil, topTaggedMessageIdNamespaces: [cloud], tag: nil,
                    appendMessagesFromTheSameGroup: false, namespaces: .not(Namespaces.Message.allNonRegular),
                    orderStatistics: [], locallyAvailableOnly: true))
                XCTAssertFalse(view.isLoading || view.holeEarlier || view.holeLater)
                XCTAssertEqual(view.entries.map { $0.message.id }, [id(10), id(20)])
            }
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                XCTAssertEqual(transaction.getHoles(peerId: peer, namespace: cloud), holes)
                XCTAssertEqual(transaction.getPeerChatListInclusion(peer), archive)
            })
        }
    }

    func testBotLoginRejectsRetiredRecordsAndConflictingEnvironments() throws {
        self.initializeFoundationAccountTests()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        // This freshly created, private test directory has no atomic-state yet.
        // Use the same first-launch initialization as StateSyncFixture.
        let manager = AccountManager<TelegramAccountManagerTypes>(
            basePath: root.path, isTemporary: true, isReadOnly: false, useCaches: false, removeDatabaseOnError: true,
            accessChallenge: AccountManagerAccessChallenge(prepare: { _ in }, resolve: { current, _ in current }, finishInitialization: {}))
        let production = TelegramAccountRecordAttribute.environment(AccountEnvironmentAttribute(environment: .production))
        let test = TelegramAccountRecordAttribute.environment(AccountEnvironmentAttribute(environment: .test))
        XCTAssertTrue(jerkgramBotRecordAllowed([test], testing: true))
        XCTAssertTrue(jerkgramBotRecordAllowed([], testing: false))
        XCTAssertFalse(jerkgramBotRecordAllowed([test], testing: false))
        XCTAssertFalse(jerkgramBotRecordAllowed([production, test], testing: true))
        XCTAssertFalse(jerkgramBotRecordAllowed([test, production], testing: false))
        let id = try self.firstFoundationValue(manager.transaction { transaction -> AccountRecordId in
            let id = transaction.createRecord([])
            transaction.setCurrentId(id)
            XCTAssertTrue(jerkgramBotLoginOwner(transaction, id, testing: false))
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, id, testing: true))
            return id
        })
        try self.firstFoundationValue(logoutFromAccount(id: id, accountManager: manager, alreadyLoggedOutRemotely: false))
        try self.firstFoundationValue(manager.transaction { transaction -> Void in
            XCTAssertEqual(transaction.getCurrent()?.0, id)
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, id, testing: false))
            let other = transaction.createRecord([production])
            transaction.setCurrentId(other)
            XCTAssertTrue(jerkgramBotLoginOwner(transaction, other, testing: false))
            guard let pending = transaction.createAuth([test]) else { return XCTFail() }
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, other, testing: false))
            XCTAssertTrue(jerkgramBotLoginOwner(transaction, pending.id, testing: true))
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, pending.id, testing: false))
            transaction.removeAuth()
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, pending.id, testing: true))
            guard let conflict = transaction.createAuth([test, production]) else { return XCTFail() }
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, conflict.id, testing: false))
            XCTAssertFalse(jerkgramBotLoginOwner(transaction, conflict.id, testing: true))
        })
    }

    func testBotHistoryReservationAndRecoveryKeepCurrentWindowAndRespectTerminalStates() throws {
        typealias Checkpoint = JerkgramBotHistoryCheckpoint
        var state = Checkpoint(owner: -106, peer: 668, testing: false)
        XCTAssertEqual(state.reserve(at: 10), .state)
        var lost = try XCTUnwrap(PreferencesEntry(state)?.get(Checkpoint.self))
        XCTAssertNil(lost.reserve(at: 11))
        XCTAssertEqual(lost.stop, .interruptedState)
        lost.reopen(at: 12)
        XCTAssertNotEqual(state.generation, lost.generation)
        XCTAssertEqual(lost.reserve(at: 13), .state)
        lost.stop = .softReset
        lost.reopen(at: 14)
        XCTAssertEqual(lost.softResetRecoveryVersion, 1)
        XCTAssertEqual(lost.reserve(at: 15), .state)
        lost.stop = .softReset
        lost.reopen(at: 16)
        XCTAssertEqual(lost.stop, .softReset)
        state.accept(.init(pts: 12, qts: 1, date: 50, seq: 4), unread: 2, at: 11)
        let first = try XCTUnwrap(state.next)
        XCTAssertEqual(state.reserve(at: 12), .page(first))
        var invalid = state
        XCTAssertFalse(invalid.admit(first, final: false, messages: 1, users: 0, chats: 0, updates: 0, encrypted: 0, at: 12))
        XCTAssertEqual(invalid.stop, .nonadvancing)
        invalid = state
        XCTAssertFalse(invalid.admit(first, final: true, messages: 5001, users: 0, chats: 0, updates: 0, encrypted: 0, at: 12))
        XCTAssertEqual(invalid.stop, .limit)
        XCTAssertFalse(invalid.renew(at: 13))
        state.next = .init(pts: 9, qts: 1, date: 40, seq: 1)
        state.committedPages = 1
        state.stop = .deadline
        let serialized = try XCTUnwrap(PreferencesEntry(state))
        var resume = try XCTUnwrap(serialized.get(Checkpoint.self))
        XCTAssertTrue(resume.renew(at: 131))
        XCTAssertEqual(resume.historyWindow, 1)
        XCTAssertEqual(resume.generation, state.generation)
        XCTAssertEqual(resume.next, state.next)
        XCTAssertEqual(resume.committedPages, 0)
        XCTAssertNil(resume.reserve(at: 130))
        XCTAssertEqual(resume.stop, .clockChanged)
        for terminal in [Checkpoint.Stop.corrupt, .completed, .replaced, .loggedOut, .tooLong] {
            var terminalState = state
            terminalState.stop = terminal
            terminalState.reopen(at: 200)
            XCTAssertEqual(terminalState.stop, terminal)
            XCTAssertNil(terminalState.reserve(at: 201))
        }
    }

    func testBotHistoryCheckpointAndSparseInsertionSharePostboxWithoutLiveSideEffects() throws {
        let me = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(91001))
        let peer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(91002))
        let owner = JerkgramBotHistoryOwner(record: -13, peer: me, testing: false)
        func user(_ id: PeerId, _ hash: TelegramPeerAccessHash?, historical: Bool = false) -> TelegramUser {
            TelegramUser(id: id, accessHash: hash, firstName: historical ? "Old" : "Current", lastName: nil,
                username: historical ? "previous" : "new", phone: nil, photo: [],
                botInfo: historical ? nil : BotUserInfo(flags: [], inlinePlaceholder: "new"),
                restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: !historical,
                nameColor: nil, backgroundEmojiId: historical ? nil : 7, profileColor: nil, profileBackgroundEmojiId: nil,
                subscriberCount: historical ? nil : 25, verificationIconFileId: historical ? nil : 99,
                linkedCommunityId: historical ? nil : peer)
        }
        let currentUser = user(me, nil)
        let oldUser = user(me, .personal(15), historical: true)
        let enriched = try XCTUnwrap(JerkgramBotHistoryPage.historicalPeer(currentUser, oldUser) as? TelegramUser)
        XCTAssertEqual(enriched, user(me, .personal(15)))
        XCTAssertEqual(enriched.linkedCommunityId, peer)
        XCTAssertEqual(enriched.verificationIconFileId, 99)
        XCTAssertTrue((JerkgramBotHistoryPage.historicalPeer(nil, oldUser) as? TelegramUser) === oldUser)
        XCTAssertTrue((JerkgramBotHistoryPage.historicalPeer(enriched, user(me, .personal(19))) as? TelegramUser) === enriched)
        for rejected in [user(peer, .personal(8)), user(me, .genericPublic(42)), user(me, .personal(0)), user(me, nil)] {
            XCTAssertTrue((JerkgramBotHistoryPage.historicalPeer(currentUser, rejected) as? TelegramUser) === currentUser)
        }
        let live = AuthorizedAccountState.State(pts: 200, qts: 2, date: 70, seq: 9)
        let first = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 401)
        let second = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 402)
        func entry(_ id: MessageId) -> StoreMessage {
            StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                timestamp: 500 + id.id, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: peer, text: "history", attributes: [], media: [])
        }
        try self.withFoundationPostbox({ box in
            var actions = 0
            let action = box.installStoreMessageAction(peerId: peer) { _, _ in actions += 1 }
            defer { action.dispose() }
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(owner.read(tx, initialize: true))
                let bot = TelegramUser(id: me, accessHash: nil, firstName: "Bot", lastName: nil, username: nil,
                    phone: nil, photo: [], botInfo: BotUserInfo(flags: [], inlinePlaceholder: nil), restrictionInfo: nil,
                    flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil,
                    backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
                tx.updatePeersInternal([bot], update: { _, incoming in incoming })
                tx.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2, peerId: me,
                                                   state: live, invalidatedChannels: []))
                owner.newLogin(tx)
                guard var current = owner.read(tx) else { return XCTFail() }
                XCTAssertEqual(current.reserve(at: 100), .state)
                current.accept(.init(pts: 10, qts: 0, date: 90, seq: 1), unread: 1, at: 102)
                XCTAssertNotNil(current.reserve(at: 103))
                tx.addSparseHistory([entry(first)])
                XCTAssertEqual(actions, 0)
                XCTAssertTrue(owner.save(current, in: tx))
                _ = tx.addMessages([entry(second)], location: .Random)
                XCTAssertEqual(actions, 1)
            })
            #if JERKGRAM_PERF_AUDIT
            // Do not mistake a failed read for an empty checkpoint, even
            // while the preferences cache holds the most recent write.
            box.interruptHistoryReadForTesting(.body)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(owner.read(tx, initialize: true))
                XCTAssertEqual(owner.read(tx)?.reservedPages, 1)
            })
            #endif
        }, reopen: [{ box in
            try self.firstFoundationValue(box.transaction { tx -> Void in
                guard let restored = owner.read(tx) else { return XCTFail() }
                XCTAssertEqual(restored.reservedPages, 1)
                XCTAssertEqual(restored.committedPages, 0)
                XCTAssertEqual(restored.next?.pts, 1)
                XCTAssertTrue(tx.messageExists(id: first) && tx.messageExists(id: second))
                XCTAssertEqual((tx.getState() as? AuthorizedAccountState)?.state?.pts, live.pts)
                XCTAssertNil(JerkgramBotHistoryOwner(record: -14, peer: me, testing: false).read(tx))
                XCTAssertNil(JerkgramBotHistoryOwner(record: -13, peer: me, testing: true).read(tx))
                owner.newLogin(tx)
                XCTAssertNotEqual(owner.read(tx)?.generation, restored.generation)
            })
        }])
    }

    func testCumulativeReactionPagesPreserveReadersAndPagination() {
        func user(_ id: PeerId) -> EnginePeer {
            return EnginePeer(TelegramUser(id: id, accessHash: nil, firstName: "Peer", lastName: nil, username: nil,
                phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                subscriberCount: nil, verificationIconFileId: nil))
        }
        let hidden = user(PeerId(304))
        let own = user(PeerId(305))
        let other = user(PeerId(306))
        let first = EngineMessageReactionListContext.State(hasOutgoingReaction: true, totalCount: 6, items: [
            .init(peer: hidden, reaction: .builtin("👍"), timestamp: 100, timestampIsReaction: true),
            .init(peer: own, reaction: .builtin("👍"), timestamp: 101, timestampIsReaction: true)
        ], canLoadMore: true)
        let a = first.groupPresentation(excluding: [hidden.id, own.id], account: own.id)
        XCTAssertEqual(a.items.map { $0.peer.id }, [own.id])
        XCTAssertTrue(a.hasOutgoingReaction && a.canLoadMore)
        XCTAssertEqual(a.totalCount, 5)
        var second = first
        second.items.append(.init(peer: other, reaction: .builtin("👍"), timestamp: 102, timestampIsReaction: true))
        second.items.append(.init(peer: hidden, reaction: .builtin("❤️"), timestamp: 103, timestampIsReaction: true))
        second.items.append(.init(peer: hidden, reaction: nil, timestamp: 104, timestampIsReaction: false))
        second.totalCount = second.items.count
        second.canLoadMore = false
        let b = second.groupPresentation(excluding: [hidden.id], account: own.id)
        XCTAssertEqual(b.totalCount, 3)
        XCTAssertFalse(b.canLoadMore)
        XCTAssertEqual(b.items.map { $0.peer.id }, [own.id, other.id, hidden.id])
        XCTAssertNil(b.items.last?.reaction)
        XCTAssertEqual(second.groupPresentation(excluding: [], account: own.id), second)
        XCTAssertEqual(first.items.count, 2)
    }

    @MainActor
    func testJumpOmitsBlockedActorsWithoutAcknowledgingOrSkippingHoles() throws {
        let own = PeerId(300)
        let other = PeerId(301)
        let chat = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(900))
        let key = MessageCounterKey(peerId: chat, threadId: nil, kind: .reaction)
        let visibility = GroupJumpVisibility(hideMessages: false, hideReactions: true)
        let reaction = MessageReaction.Reaction.builtin("👍")
        func message(_ id: Int32, actor: PeerId) -> StoreMessage {
            let recent = ReactionsMessageAttribute.RecentPeer(value: reaction, isLarge: false, isUnseen: true,
                isMy: actor == own, peerId: actor, timestamp: nil)
            let attribute = ReactionsMessageAttribute(canViewList: true, isTags: false,
                reactions: [.init(value: reaction, count: 1, chosenOrder: nil)], recentPeers: [recent], topPeers: [])
            return StoreMessage(id: MessageId(peerId: chat, namespace: Namespaces.Message.Cloud, id: id),
                customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                timestamp: 100 + id, flags: [.Incoming], tags: [], globalTags: [], localTags: [],
                forwardInfo: nil, authorId: other, text: "test", attributes: [attribute], media: [])
        }
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                for owner in [own, other] {
                    let user = TelegramUser(id: owner, accessHash: nil, firstName: "Owner", lastName: nil, username: nil,
                        phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                        storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                        subscriberCount: nil, verificationIconFileId: nil)
                    updatePeersCustom(transaction: transaction, peers: [user], update: { _, updated in updated })
                }
                transaction.updatePeerCachedData(peerIds: Set([other]), update: { _, _ in
                    CachedUserData().withUpdatedIsBlocked(true)
                })
                _ = transaction.addMessages([message(1, actor: other), message(3, actor: own)], location: .Random)
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                func jump(_ filter: GroupJumpVisibility) -> NextUnseenMessage {
                    filter.firstVisible(transaction: tx, account: own, key: key, lowest: 1, holes: tx.getMessageCounterHoles(key))
                }
                XCTAssertFalse(GroupJumpVisibility.all.applies(to: key, transaction: tx))
                XCTAssertTrue(visibility.applies(to: key, transaction: tx))
                tx.resetMessageCounter(key, holeUpperBound: 3, count: 2, confirmed: true, answerMessageIds: [])
                tx.fillMessageCounterHole(key, range: 1...1, memberIds: [1], count: nil)
                tx.fillMessageCounterHole(key, range: 3...3, memberIds: [3], count: nil)
                XCTAssertEqual(tx.getMessageCounterMembers(key, from: 1, limit: 64), [1, 3])
                XCTAssertEqual(tx.getMessageCounterHoles(key), [2...2])
                XCTAssertEqual(jump(visibility), .loading)
                tx.fillMessageCounterHole(key, range: 2...2, memberIds: [], count: nil)
                XCTAssertEqual(jump(visibility), .message(MessageId(peerId: chat, namespace: Namespaces.Message.Cloud, id: 3)))
                XCTAssertEqual(jump(GroupJumpVisibility(hideMessages: true, hideReactions: false)), .loading)
                XCTAssertEqual(tx.getMessageCounterStats(key)?.count, 2)
                tx.updatePeerCachedData(peerIds: Set([other]), update: { _, _ in CachedUserData().withUpdatedIsBlocked(false) })
                XCTAssertEqual(jump(visibility), .message(MessageId(peerId: chat, namespace: Namespaces.Message.Cloud, id: 1)))
                XCTAssertEqual(tx.getMessageCounterStats(key)?.count, 2)
            })
        })
    }

    @MainActor
    func testMixedDeletionAndEditReopenWithRealPostbox() throws {
        let suite = "org.jerkgram.history." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = PeerId(9)
        let excluded = PeerId(10)
        let settings = JerkgramOptions(accountId: peer.toInt64(), defaults: defaults)
        settings.set(.saveDeleted, enabled: true)
        settings.set(.saveEditHistory, enabled: true)
        XCTAssertTrue(settings.retention.update { policy in
            policy.updateChat(excluded.toInt64()) { $0.captureEnabled = false }
        })
        let config = try XCTUnwrap(settings.retention.current)
        let foreign = JerkgramOptions(accountId: ~peer.toInt64(), defaults: defaults)
        foreign.set(.saveDeleted, enabled: true)
        func row(_ value: Int32, owner: PeerId, author: PeerId? = nil, text: String = "first", media: [Media] = [], attributes: [MessageAttribute] = [], timestamp: Int32? = nil, group: Int64? = nil) -> StoreMessage {
            let id = MessageId(peerId: owner, namespace: Namespaces.Message.Cloud, id: value)
            return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: group, threadId: nil,
                timestamp: timestamp ?? (100 + value), flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: author ?? owner, text: text, attributes: attributes, media: media)
        }
        let edited = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let removed = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2)
        let exception = MessageId(peerId: excluded, namespace: Namespaces.Message.Cloud, id: 3)
        let timed = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 4)
        let own = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 5)
        let incoming = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 6)
        let mapId = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 7)
        let absent = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 8)
        let sourceMap = TelegramMediaMap(latitude: 51.5, longitude: 0.1, heading: 1, accuracyRadius: 2,
            venue: nil, liveBroadcastingTimeout: 3600, liveProximityNotificationRadius: 50)
        settings.set(.deletedPortableReplies, enabled: true)
        settings.set(.preserveDeletedMedia, enabled: true)
        func history(_ tx: Transaction, _ id: MessageId) -> JerkgramMessageAttribute? {
            tx.getMessage(id)?.attributes.first(where: { $0 is JerkgramMessageAttribute }) as? JerkgramMessageAttribute
        }
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                    peerId: peer, state: nil, invalidatedChannels: []))
                for owner in [peer, excluded] {
                    let user = TelegramUser(id: owner, accessHash: nil, firstName: "Owner", lastName: nil, username: nil,
                        phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                        storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                        subscriberCount: nil, verificationIconFileId: nil)
                    updatePeersCustom(transaction: transaction, peers: [user], update: { _, updated in updated })
                }
                _ = transaction.addMessages([row(1, owner: peer), row(2, owner: peer), row(3, owner: excluded),
                    row(5, owner: peer), row(6, owner: peer, author: excluded),
                    row(7, owner: peer, text: "", media: [sourceMap]),
                    row(8, owner: peer),
                    row(4, owner: peer, attributes: [AutoremoveTimeoutMessageAttribute(timeout: 30, countdownBeginTime: nil)])],
                    location: .UpperHistoryBlock)
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let other = JerkgramMessageHistory(transaction: tx, historyOptions: foreign)
                XCTAssertTrue(other.retainedMessageIds([edited]).isEmpty)
                let replay = JerkgramMessageHistory(transaction: tx, historyOptions: settings)
                tx.updateMessage(edited) { old in
                    let incoming = row(1, owner: peer, text: "second", attributes: [EditedMessageAttribute(date: 301, isHidden: false)])
                    let merged = mergedServerMessageUpdate(previous: old, updated: incoming)
                    return .update(replay.withPreviousVersion(old, incoming: locallyRenderedMessage(message: incoming, peers: old.peers.reduce(into: [PeerId: Peer]()) { $0[$1.0] = $1.1 }), merged: merged))
                }
                guard let remote = tx.getMessage(removed) else { return XCTFail("Missing initial candidate") }
                var serverDeletes = [MessageId]()
                let witness = StoredMessageConfirmationDeletionReporters.shared.register(mediaBox: box.mediaBox,
                    historyOptions: { settings }, report: { ids, _ in serverDeletes.append(contentsOf: ids) })
                let confirmation = StoredMessageConfirmation(existing: [], peers: AccumulatedPeers(), missing: [removed])
                for expected in [[removed], []] {
                    let result = applyStoredMessageConfirmation(transaction: tx, accountPeerId: peer, mediaBox: box.mediaBox,
                        confirmation: confirmation, versions: [removed: StoredMessageRevision(remote)])
                    XCTAssertEqual(result, expected)
                }
                witness.dispose()
                XCTAssertEqual(serverDeletes, [removed])
                XCTAssertEqual(history(tx, removed)?.isDeleted, true)
                XCTAssertEqual(replay.retainedMessageIds([removed, exception, timed, removed]), Set([removed]))
                XCTAssertNil(history(tx, exception))
                XCTAssertNil(history(tx, timed))
                XCTAssertEqual(replay.retainedMessageIds([mapId]), Set([mapId]))
                deleteMessagesInteractively(transaction: tx, stateManager: nil, postbox: box,
                    messageIds: [own, incoming], type: .forEveryone, removeIfPossiblyDelivered: true, historyOptions: settings)
                XCTAssertEqual(history(tx, own)?.isDeleted, true)
                XCTAssertNil(tx.getMessage(incoming))
                let observed = history(tx, own)?.deletedObservedAtMs
                XCTAssertNotNil(observed)
                XCTAssertEqual(replay.retainedMessageIds([own]), Set([own]))
                XCTAssertEqual(history(tx, own)?.deletedObservedAtMs, observed)
                // A response confirmed before the local write can arrive after it.
                // Re-read the current row on every commit, including duplicates.
                for id in [absent, removed, own, removed] {
                    applyConfirmedHistoryAbsence(transaction: tx, mediaBox: box.mediaBox, id: id, previous: tx.getMessage(id))
                }
                XCTAssertNil(tx.getMessage(absent))
                XCTAssertEqual(history(tx, own)?.deletedObservedAtMs, observed)
                if let retained = tx.getMessage(removed) {
                    let live = mergedHistoryValidationMessage(current: retained, answer: row(2, owner: peer))
                    XCTAssertFalse(live.attributes.contains { $0 is JerkgramMessageAttribute })
                } else {
                    XCTFail("Validation erased the local copy")
                }
                tx.updateMessage(edited) { current in
                    let protected = row(1, owner: peer, attributes: [AutoremoveTimeoutMessageAttribute(timeout: 1, countdownBeginTime: nil)])
                    let reset = mergedHistoryValidationMessage(current: current, answer: protected)
                    XCTAssertFalse(reset.attributes.contains { $0 is JerkgramMessageAttribute })
                    let another = mergedHistoryValidationMessage(current: current, answer: row(8, owner: peer))
                    XCTAssertFalse(another.attributes.contains { $0 is JerkgramMessageAttribute })
                    let refreshed = row(1, owner: peer, text: "third", attributes: [EditedMessageAttribute(date: 303, isHidden: false)])
                    return .update(mergedHistoryValidationMessage(current: current, answer: refreshed))
                }
                let since = FetchedAnswerAge.now()
                let missing = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 33)
                let clean = row(33, owner: peer)
                XCTAssertFalse(jerkgramStageMissingHistory([clean, row(8, owner: peer)], transaction: tx, since: since))
                XCTAssertNil(tx.getMessage(missing))
                tx.recordMessageEdit(row(34, owner: peer, text: "newer"))
                XCTAssertFalse(jerkgramStageMissingHistory([clean, row(34, owner: peer)], transaction: tx, since: since))
                XCTAssertFalse(jerkgramStageMissingHistory([clean], transaction: tx, since: since - FetchedAnswerAge.maximum - 1))
                XCTAssertNil(tx.getMessage(missing))
                XCTAssertTrue(jerkgramStageMissingHistory([clean], transaction: tx, since: since))
                XCTAssertEqual(tx.getMessage(missing)?.text, "first")
                let identity = tx.getMessage(edited)?.stableId
                for stamp: Int32 in [101, 156] {
                    _ = tx.addMessages([row(1, owner: peer, text: "third", attributes: [
                        RestrictedContentMessageAttribute(rules: [])
                    ], timestamp: stamp)], location: .Random)
                    guard let moved = tx.getMessage(edited) else { return XCTFail("History refresh lost the row") }
                    XCTAssertEqual(moved.stableId, identity)
                    XCTAssertEqual(moved.timestamp, stamp)
                    let positions = tx.retainedHistoryIndices(peerId: peer, namespace: Namespaces.Message.Cloud)
                    XCTAssertEqual(positions.filter { $0.id == edited }, [moved.index])
                    XCTAssertFalse(positions.contains { $0.id.peerId != peer || $0.id.namespace != Namespaces.Message.Cloud })
                    XCTAssertEqual(history(tx, edited)?.editHistoryTexts, ["first"])
                    var batch = JerkgramHistoryIndexBatch()
                    XCTAssertTrue(batch.admit(moved, settings: settings, transaction: tx))
                }
            })
            let committed = try self.firstFoundationValue(box.retainedHistoryTransaction { tx in
                tx.afterCommit { XCTFail("Rollback published a destructive side effect") }
                tx.deleteMessages([edited], forEachMedia: nil)
                return false
            })
            XCTAssertFalse(committed)
        }, reopen: [{ box in
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertEqual(history(tx, edited)?.editHistoryTexts, ["first"])
                XCTAssertEqual(tx.getMessage(edited)?.text, "third")
                let restoredKeys = tx.retainedHistoryIndices(peerId: peer, namespace: Namespaces.Message.Cloud)
                XCTAssertEqual(restoredKeys.filter { $0.id == edited }, [MessageIndex(id: edited, timestamp: 156)])
                XCTAssertEqual(restoredKeys.filter { $0.id == own }.count, 1)
                XCTAssertTrue(restoredKeys.allSatisfy { tx.getMessage($0.id)?.index == $0 })
                XCTAssertNil(tx.getMessage(absent))
                XCTAssertEqual(history(tx, edited)?.editHistoryDates, ["301"])
                XCTAssertEqual(history(tx, removed)?.isDeleted, true)
                XCTAssertEqual(history(tx, own)?.isDeleted, true)
                // A delayed cloud action cannot approve a new local copy.
                deleteMessagesInteractively(transaction: tx, stateManager: nil, postbox: box,
                    messageIds: [own], type: .forEveryone, removeIfPossiblyDelivered: true, historyOptions: settings, requireLiveMessages: true)
                XCTAssertEqual(history(tx, own)?.isDeleted, true)
                deleteMessagesInteractively(transaction: tx, stateManager: nil, postbox: box,
                    messageIds: [own], type: .forLocalPeer, removeIfPossiblyDelivered: true, historyOptions: settings)
                XCTAssertNil(tx.getMessage(own))
                XCTAssertFalse(tx.retainedHistoryIndices(peerId: peer, namespace: Namespaces.Message.Cloud).contains { $0.id == own })
                func reply(_ attributes: [MessageAttribute], with attachment: AnyMediaReference? = nil) -> EnqueueMessage {
                    let outgoing = EnqueueMessage.message(text: "reply", attributes: attributes, inlineStickers: [:],
                        mediaReference: attachment, threadId: nil,
                        replyToMessageId: EngineMessageReplySubject(messageId: mapId, quote: nil, innerSubject: nil),
                        replyToStoryId: nil, localGroupingKey: nil, correlationId: 7, bubbleUpEmojiOrStickersets: [])
                    return portableDeletedReply(outgoing, options: settings, peerId: peer, transaction: tx, mediaBox: box.mediaBox, language: "en").first
                }
                guard case let .message(text, _, _, media, _, subject, _, _, correlation, _) = reply([]),
                      let map = media?.media as? TelegramMediaMap else {
                    return XCTFail("Missing retained location")
                }
                XCTAssertTrue(text.hasSuffix("reply"))
                XCTAssertNil(subject)
                XCTAssertEqual(correlation, 7)
                XCTAssertEqual(map.latitude, sourceMap.latitude)
                XCTAssertNil(map.liveBroadcastingTimeout)
                XCTAssertNil(map.liveProximityNotificationRadius)
                guard case let .message(_, _, _, scheduled, _, _, _, _, _, _) = reply([
                    OutgoingScheduleInfoMessageAttribute(scheduleTime: 12345, repeatPeriod: nil)
                ]) else { return XCTFail() }
                XCTAssertNil(scheduled)
                guard case let .message(_, _, _, original, _, _, _, _, _, _) = reply([], with: .standalone(media: sourceMap)) else { return XCTFail() }
                XCTAssertEqual((original?.media as? TelegramMediaMap)?.liveBroadcastingTimeout, 3600)
                let local = JerkgramMessageAttribute(originalText: nil, editHistoryTexts: [], editHistoryDates: [],
                    isDeleted: true, deletedAt: 12, deletedObservedAtMs: 12000)
                let albumId = MessageId(peerId: excluded, namespace: Namespaces.Message.Cloud, id: 21)
                _ = tx.addMessages([row(21, owner: excluded, text: "Private", media: [sourceMap], attributes: [local], group: 7),
                                    row(22, owner: excluded, text: "Other", media: [sourceMap], attributes: [local], group: 7)], location: .Random)
                let flags: [CachedUserFlags?] = [nil, [], [.myCopyProtectionEnabled], [.copyProtectionEnabled], []]
                for current in flags {
                    tx.updatePeerCachedData(peerIds: [excluded], update: { _, _ in current.map { CachedUserData().withUpdatedFlags($0) } })
                    let outgoing = EnqueueMessage.message(text: "reply", attributes: [], inlineStickers: [:],
                        mediaReference: nil, threadId: nil, replyToMessageId: EngineMessageReplySubject(messageId: albumId, quote: nil, innerSubject: nil),
                        replyToStoryId: nil, localGroupingKey: nil, correlationId: 99, bubbleUpEmojiOrStickersets: [])
                    let result = portableDeletedReply(outgoing, options: settings, peerId: excluded, transaction: tx, mediaBox: box.mediaBox, language: "en")
                    guard case let .message(body, _, _, media, _, subject, _, _, _, _) = result.first else { return XCTFail() }
                    XCTAssertNil(subject)
                    if current?.isEmpty == true {
                        XCTAssertTrue(body.contains("Private"))
                        XCTAssertNotNil(media)
                    } else {
                        XCTAssertEqual(body, "reply")
                        XCTAssertNil(media)
                        XCTAssertTrue(result.rest.isEmpty)
                    }
                }
                XCTAssertEqual(tx.getMessage(edited)?.isVisibleInJerkgramHistory(showDeleted: false), true)
                XCTAssertEqual(tx.getMessage(removed)?.isVisibleInJerkgramHistory(showDeleted: false), false)
                XCTAssertEqual(tx.getMessage(removed)?.isVisibleInJerkgramHistory(showDeleted: true), true)
                XCTAssertEqual(tx.getMessage(timed)?.isVisibleInJerkgramHistory(showDeleted: false), true)
                XCTAssertNil(expireJerkgramHistoryPage(transaction: tx, options: settings, policy: config, after: nil, nowMs: Int64.max))
                XCTAssertNotNil(history(tx, edited))
                XCTAssertNotNil(tx.getMessage(removed))
            })
            XCTAssertTrue(settings.retention.update(confirming: .history) { $0.accountPolicy.historyDuration = .days30 })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(expireJerkgramHistoryPage(transaction: tx, options: settings, policy: config, after: nil, nowMs: Int64.max))
            })
        }, { box in
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertEqual(tx.getMessage(edited)?.text, "third")
                XCTAssertNil(history(tx, edited))
                XCTAssertNil(tx.getMessage(removed))
                XCTAssertNotNil(tx.getMessage(exception))
                XCTAssertNotNil(tx.getMessage(timed))
            })
        }])
    }

    func testProfileClearCollisionRevokesDataWithoutStrandingAdmission() throws {
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle()
        let account = UUID(), duplicate = UUID()
        let first = try XCTUnwrap(lifecycle.register(instance: account, accountPeerId: 31, recordId: 1, testingEnvironment: false))
        let test = UUID()
        let original = try XCTUnwrap(lifecycle.archiveRevision(instance: account, peer: 31, record: 1))
        XCTAssertNil(lifecycle.archiveRevision(instance: account, peer: 31, record: 2))
        XCTAssertNil(lifecycle.archiveRevision(instance: duplicate, peer: 31, record: 1))
        lifecycle.register(instance: test, accountPeerId: 31, recordId: 9, testingEnvironment: true)
        XCTAssertNil(lifecycle.archiveRevision(instance: account, peer: 31, record: 1))
        XCTAssertNil(lifecycle.archiveRevision(instance: test, peer: 31, record: 9))
        // Profile keys are split by environment. The old archive path is not.
        XCTAssertTrue(lifecycle.isCurrent(first))
        lifecycle.unregister(instance: test)
        let restored = try XCTUnwrap(lifecycle.archiveRevision(instance: account, peer: 31, record: 1))
        XCTAssertNotEqual(restored, original)
        let barrier = try XCTUnwrap(lifecycle.beginClear(replacing: first))
        XCTAssertEqual(lifecycle.archiveRevision(instance: account, peer: 31, record: 1), restored)
        lifecycle.register(instance: duplicate, accountPeerId: 31, recordId: 2, testingEnvironment: false)
        XCTAssertNil(lifecycle.archiveRevision(instance: account, peer: 31, record: 1))
        XCTAssertFalse(lifecycle.isClearing(barrier))
        XCTAssertNil(lifecycle.token(instance: account, accountPeerId: 31))
        lifecycle.unregister(instance: duplicate)
        XCTAssertNil(lifecycle.token(instance: account, accountPeerId: 31))
        XCTAssertFalse(lifecycle.clearLegacy(barrier) { XCTFail("revoked clear") })
        lifecycle.finishClear(barrier)
        let next = try XCTUnwrap(lifecycle.token(instance: account, accountPeerId: 31))
        XCTAssertFalse(lifecycle.isCurrent(first))
        XCTAssertFalse(lifecycle.isCurrent(barrier))
        XCTAssertNil(lifecycle.beginClear(replacing: first))
        let second = try XCTUnwrap(lifecycle.beginClear(replacing: next))
        lifecycle.finishClear(barrier)
        XCTAssertTrue(lifecycle.isClearing(second))
        lifecycle.finishClear(second)
        XCTAssertTrue(lifecycle.isCurrent(second))
    }

    @MainActor
    func testConfirmedMediaTimerSurvivesRefreshAndRejectsAnObsoleteJob() throws {
        let peer = PeerId(9)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let start: Int32 = 1_900_000_000
        func photo(_ value: Int64, start: Int32? = nil) -> StoreMessage {
            let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: value),
                representations: [], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
            let timer = AutoclearTimeoutMessageAttribute(timeout: 30, countdownBeginTime: start, confirmedBurn: start != nil)
            return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: peer, text: "", attributes: [timer], media: [image])
        }
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { tx -> Void in
                _ = tx.addMessages([photo(10, start: start)], location: .UpperHistoryBlock)
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                tx.updateMessage(id) { _ in .update(photo(10)) }
            })
        }, reopen: [{ box in
            let entry = try XCTUnwrap(self.firstFoundationValue(box.timestampBasedMessageAttributesView(tag: 1)).head)
            XCTAssertEqual(entry.timestamp, start + 30)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertEqual(tx.getMessage(id)?.autoclearAttribute?.confirmedBurn, true)
                XCTAssertTrue(tx.isCurrentTimestampBasedAttribute(entry))
                tx.updateMessage(id) { _ in .update(photo(11, start: start + 5)) }
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertFalse(tx.isCurrentTimestampBasedAttribute(entry))
                XCTAssertEqual(tx.getMessage(id)?.autoclearAttribute?.countdownBeginTime, start + 5)
                tx.updateMessage(id) { _ in .update(photo(12)) }
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(tx.getMessage(id)?.autoclearAttribute?.countdownBeginTime)
                XCTAssertFalse(tx.isCurrentTimestampBasedAttribute(entry))
            })
        }])
    }

    @MainActor
    func testAuthorTopicCursorKeepsSparseRowsAcrossMovesAndReopen() throws {
        let peer = PeerId(9)
        let other = PeerId(10)
        let lower = MessageIndex.lowerBound(peerId: peer, namespace: Namespaces.Message.Cloud)
        let upper = MessageIndex.upperBound(peerId: peer, namespace: Namespaces.Message.Cloud)
        func id(_ value: Int32) -> MessageId {
            MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: value)
        }
        func row(_ value: Int32, thread: Int64) -> StoreMessage {
            // Same-second rows must page by the complete index, including ID.
            StoreMessage(id: id(value), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: thread,
                timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: value > 4 && thread == 1 ? other : peer, text: "test", attributes: [], media: [])
        }
        func check(_ box: Postbox, moved: Bool) throws {
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let first = tx.checkedAuthorHistoryPage(from: upper, to: lower, limit: 128, authors: [peer], threadId: 1)
                XCTAssertEqual(first?.rows.count, 0)
                guard let next = first?.next else { return XCTFail("Unmatched topic page lost its cursor") }
                XCTAssertEqual(next, MessageIndex(id: id(6), timestamp: 100))
                let last = tx.checkedAuthorHistoryPage(from: next, to: lower, limit: 128, authors: [peer], threadId: 1)
                XCTAssertEqual(last?.rows.map { $0.id }, moved ? [id(2)] : [id(4), id(2)])
                guard let end = last?.next else { return XCTFail("Missing topic tail") }
                let empty = tx.checkedAuthorHistoryPage(from: end, to: lower, limit: 128, authors: [peer], threadId: 1)
                XCTAssertEqual(empty?.rows.count, 0)
                XCTAssertNil(empty?.next)
                let sibling = tx.checkedAuthorHistoryPage(from: upper, to: lower, limit: 256, authors: [peer], threadId: 7)
                XCTAssertEqual(sibling?.rows.count, moved ? 131 : 130)
                XCTAssertEqual(sibling?.rows.contains(where: { $0.id == id(4) }), moved)
            })
        }
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { tx -> Void in
                for owner in [peer, other] {
                    let user = TelegramUser(id: owner, accessHash: nil, firstName: "Author", lastName: nil, username: nil,
                        phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                        storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                        subscriberCount: nil, verificationIconFileId: nil)
                    updatePeersCustom(transaction: tx, peers: [user], update: { _, updated in updated })
                }
                tx.addSparseHistory((Int32(1) ... 260).map { row($0, thread: $0.isMultiple(of: 2) ? 1 : 7) })
            })
            try check(box, moved: false)
            #if JERKGRAM_PERF_AUDIT
            box.interruptHistoryReadForTesting(.page)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(tx.checkedAuthorHistoryPage(from: upper, to: lower, limit: 128, authors: [peer], threadId: 1))
            })
            #endif
            try self.firstFoundationValue(box.transaction { tx -> Void in
                tx.updateMessage(id(4)) { _ in .update(row(4, thread: 7)) }
            })
            try check(box, moved: true)
        }, reopen: [{ box in
            try check(box, moved: true)
        }])
    }

    @MainActor
    func testReviewedHistoryClearRefusesAnotherPostboxAndChangedRows() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = PeerId(9)
        let settings = JerkgramOptions(accountId: peer.toInt64(), defaults: defaults)
        settings.set(.saveDeleted, enabled: true)
        settings.set(.saveEditHistory, enabled: true)
        func row(_ value: Int32, owner: PeerId, text: String = "first", attributes: [MessageAttribute] = []) -> StoreMessage {
            let id = MessageId(peerId: owner, namespace: Namespaces.Message.Cloud, id: value)
            return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil,
                timestamp: 100 + value, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil,
                authorId: owner, text: text, attributes: attributes, media: [])
        }
        let ids = (1 ... 130).map { MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: Int32($0)) }
        func review(_ box: Postbox, removing: JerkgramMessageHistorySelection? = nil, allowed: Bool = true) throws -> JerkgramMessageHistorySelection {
            try self.firstFoundationValue(jerkgramHistorySelection(postbox: box, options: settings, removing: removing, allowed: { allowed }))
        }
        var previous: JerkgramMessageHistorySelection?
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                    peerId: peer, state: nil, invalidatedChannels: []))
                for owner in [peer] {
                    let user = TelegramUser(id: owner, accessHash: nil, firstName: "Owner", lastName: nil, username: nil,
                        phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                        storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                        subscriberCount: nil, verificationIconFileId: nil)
                    updatePeersCustom(transaction: transaction, peers: [user], update: { _, updated in updated })
                }
                _ = transaction.addMessages(ids.map { row($0.id, owner: peer) }, location: .UpperHistoryBlock)
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let replay = JerkgramMessageHistory(transaction: tx, historyOptions: settings)
                XCTAssertEqual(replay.retainedMessageIds(Array(ids.dropFirst())).count, 129)
                tx.updateMessage(ids[0]) { old in
                    let incoming = row(1, owner: peer, text: "live", attributes: [EditedMessageAttribute(date: 301, isHidden: false)])
                    let merged = mergedServerMessageUpdate(previous: old, updated: incoming)
                    return .update(replay.withPreviousVersion(old, incoming: locallyRenderedMessage(message: incoming, peers: old.peers.reduce(into: [PeerId: Peer]()) { $0[$1.0] = $1.1 }), merged: merged))
                }
            })
            let lower = MessageIndex.lowerBound(peerId: peer, namespace: Namespaces.Message.Cloud)
            let upper = MessageIndex.upperBound(peerId: peer, namespace: Namespaces.Message.Cloud)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let first = tx.checkedAuthorHistoryPage(from: lower, to: upper, limit: 128, authors: [peer], threadId: nil)
                XCTAssertEqual(first?.rows.map { $0.id }, Array(ids.prefix(128)))
                let skipped = tx.checkedAuthorHistoryPage(from: lower, to: upper, limit: 128, authors: [PeerId(10)], threadId: nil)
                XCTAssertEqual(skipped?.rows.count, 0)
                guard let next = skipped?.next else { return XCTFail("Unmatched page lost its cursor") }
                XCTAssertEqual(first?.next, next)
                let last = tx.checkedAuthorHistoryPage(from: next, to: upper, limit: 128, authors: [peer], threadId: nil)
                XCTAssertEqual(last?.rows.map { $0.id }, Array(ids.suffix(2)))
            })
            #if JERKGRAM_PERF_AUDIT
            box.interruptHistoryReadForTesting(.page)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertNil(tx.checkedAuthorHistoryPage(from: lower, to: upper, limit: 128, authors: [peer], threadId: nil))
            })
            #endif
            let selected = try review(box)
            XCTAssertGreaterThan(selected.bytes, 0)
            XCTAssertFalse(selected.incomplete)
            var seen = Set<MessageId>()
            let export = jerkgramCollectHistory(postbox: box, options: settings, allowed: { true }) { message, attribute in
                guard attribute.isDeleted == (message.id != ids[0]) else { return false }
                return seen.insert(message.id).inserted
            }
            XCTAssertTrue(try self.firstFoundationValue(export))
            XCTAssertEqual(seen, Set(ids))
            seen.removeAll()
            XCTAssertTrue(try self.firstFoundationValue(export))
            XCTAssertEqual(seen, Set(ids))
            let other = JerkgramOptions(accountId: 10, defaults: defaults)
            XCTAssertFalse(try self.firstFoundationValue(jerkgramCollectHistory(postbox: box, options: other, allowed: { true }) { _, _ in
                XCTFail("Foreign account data"); return false
            }))
            var consumed = 0
            let revoked = jerkgramCollectHistory(postbox: box, options: settings, allowed: { consumed < 65 }) { _, _ in
                consumed += 1
                return true
            }
            XCTAssertFalse(try self.firstFoundationValue(revoked))
            XCTAssertEqual(consumed, 65)
            XCTAssertEqual(try review(box).bytes, selected.bytes)
            #if JERKGRAM_PERF_AUDIT
            seen.removeAll()
            box.interruptHistoryReadForTesting(.page, after: 1)
            XCTAssertFalse(try self.firstFoundationValue(export))
            XCTAssertEqual(seen.count, 64)
            let proofCollection = applicationSpecificItemCacheCollectionId(57)
            box.interruptHistoryReadForTesting(.body)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                guard let first = tx.itemCacheKeys(collectionId: proofCollection, after: nil, limit: 1).first else {
                    return XCTFail("Missing history marker")
                }
                let item = ItemCacheEntryId(collectionId: proofCollection, key: first)
                guard case .failed = tx.checkedItemCacheEntry(id: item) else {
                    return XCTFail("Interrupted read must be distinguishable from absence")
                }
                guard case let .entry(entry) = tx.checkedItemCacheEntry(id: item) else {
                    return XCTFail("A successful retry must return the original entry")
                }
                XCTAssertEqual(tx.retrieveItemCacheEntry(id: item), entry)
                let key = ValueBoxKey(length: 1)
                key.setInt8(0, value: 1)
                guard case .missing = tx.checkedItemCacheEntry(id: ItemCacheEntryId(collectionId: proofCollection, key: key)) else {
                    return XCTFail("Empty query must allow creation")
                }
                XCTAssertFalse(tx.confirmedMissingHistoryIndex(ids[0]))
                XCTAssertTrue(tx.confirmedMissingHistoryIndex(MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 131)))
            })
            box.interruptHistoryReadForTesting(.body)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let replay = JerkgramMessageHistory(transaction: tx, historyOptions: settings)
                XCTAssertTrue(replay.retainedMessageIds([ids[0]]).isEmpty)
                XCTAssertEqual(tx.getMessage(ids[0])?.text, "live")
            })
            let afterFailedCapture = try review(box)
            XCTAssertEqual(afterFailedCapture.bytes, selected.bytes)
            XCTAssertTrue(afterFailedCapture.captureStatus.storageUnavailable)
            XCTAssertEqual(afterFailedCapture.captureStatus.droppedNewEvents, 1)
            XCTAssertEqual(selected.captureStatus.droppedNewEvents, 0)
            XCTAssertEqual(other.historyCapture.droppedNewEvents, 0)
            box.interruptHistoryReadForTesting(.page, after: 1)
            let interrupted = try review(box)
            XCTAssertTrue(interrupted.incomplete)
            XCTAssertNil(interrupted.verifiedMessagesOnly)
            XCTAssertFalse(interrupted.verifiedMessagesEmpty)
            XCTAssertTrue(try review(box, removing: interrupted).incomplete)
            box.interruptHistoryReadForTesting(.page)
            XCTAssertTrue(try review(box, removing: selected).incomplete)
            #endif
            XCTAssertTrue(try review(box, removing: selected, allowed: false).incomplete)
            XCTAssertEqual(try review(box).bytes, selected.bytes)
            // Unsupported data in one page must not authorize the other
            // reviewed pages or a later retry with a now incomplete review.
            let foreignKey = ValueBoxKey(length: 1)
            foreignKey.setInt8(0, value: 0)
            let foreign = ItemCacheEntryId(collectionId: applicationSpecificItemCacheCollectionId(57), key: foreignKey)
            let raw = CodableEntry(data: Data([0x7f]))
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.putItemCacheEntry(id: foreign, entry: raw)
            })
            let mixed = try review(box)
            XCTAssertTrue(mixed.incomplete)
            XCTAssertEqual(mixed.bytes, selected.bytes)
            XCTAssertTrue(try review(box, removing: mixed).incomplete)
            XCTAssertTrue(try review(box, removing: selected).incomplete)
            XCTAssertEqual(try review(box).bytes, selected.bytes)
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                XCTAssertEqual(transaction.retrieveItemCacheEntry(id: foreign), raw)
                transaction.removeItemCacheEntry(id: foreign)
            })
            XCTAssertTrue(try review(box, removing: mixed).incomplete)
            XCTAssertEqual(try review(box).bytes, selected.bytes)
            previous = selected
        }, reopen: [{ box in
            let stale = try XCTUnwrap(previous)
            XCTAssertTrue(try review(box, removing: stale).incomplete)
            let current = try review(box)
            XCTAssertEqual(current.bytes, stale.bytes)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                tx.updateMessage(ids[0]) { old in
                    let replay = JerkgramMessageHistory(transaction: tx, historyOptions: settings)
                    let incoming = row(1, owner: peer, text: "new", attributes: [EditedMessageAttribute(date: 302, isHidden: false)])
                    return .update(replay.withPreviousVersion(old, incoming: locallyRenderedMessage(message: incoming, peers: old.peers.reduce(into: [PeerId: Peer]()) { $0[$1.0] = $1.1 }), merged: mergedServerMessageUpdate(previous: old, updated: incoming)))
                }
            })
            XCTAssertTrue(try review(box, removing: current).incomplete)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertTrue(ids.dropFirst().allSatisfy { tx.getMessage($0) != nil })
                XCTAssertEqual(tx.getMessage(ids[0])?.text, "new")
                XCTAssertTrue(tx.getMessage(ids[0])?.attributes.contains(where: { $0 is JerkgramMessageAttribute }) == true)
            })
            #if JERKGRAM_PERF_AUDIT
            let retry = try review(box)
            box.interruptHistoryReadForTesting(.verification)
            XCTAssertTrue(try review(box, removing: retry).incomplete)
            let remaining = try review(box)
            XCTAssertLessThan(remaining.bytes, retry.bytes)
            XCTAssertGreaterThan(remaining.bytes, 0)
            // The first page may already be committed. A failed read-back
            // must not proceed to later pages or authorize the stale review.
            XCTAssertTrue(try review(box, removing: retry).incomplete)
            XCTAssertEqual(try review(box).bytes, remaining.bytes)
            #endif
            let refreshed = try review(box)
            XCTAssertGreaterThan(refreshed.bytes, 0)
            XCTAssertFalse(try review(box, removing: refreshed).incomplete)
        }, { box in
            XCTAssertEqual(try review(box).bytes, 0)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                XCTAssertEqual(tx.getMessage(ids[0])?.text, "new")
                XCTAssertFalse(tx.getMessage(ids[0])?.attributes.contains(where: { $0 is JerkgramMessageAttribute }) == true)
                XCTAssertTrue(ids.dropFirst().allSatisfy { tx.getMessage($0) == nil })
            })
        }])
    }

    @MainActor
    func testRetainedMediaReadsOnlyCommittedObservationAfterReopen() throws {
        XCTAssertEqual(JerkgramArchiveAttachment.leaf(resource: "doc/alpha%1", image: false,
            filename: "file.opus", mime: "audio/ogg"), "doc_alpha_1.opus")
        XCTAssertEqual(JerkgramArchiveAttachment.leaf(resource: "doc/alpha%1", image: false,
            filename: nil, mime: "audio/opus"), "doc_alpha_1.ogg")
        XCTAssertEqual(JerkgramArchiveAttachment.leaf(resource: "photo", image: true, filename: nil, mime: nil), "photo.jpg")
        XCTAssertNil(JerkgramArchiveAttachment.leaf(resource: ".hidden", image: true, filename: nil, mime: nil))
        let suite = "org.jerkgram.media." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = PeerId(18123)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 8)
        let album = [id, MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 9)]
        let settings = JerkgramOptions(accountId: peer.toInt64(), defaults: defaults)
        for option: JerkgramOption in [.saveDeleted, .preserveDeletedMedia, .deletedPortableReplies] {
            settings.set(option, enabled: true)
        }
        let bytes = Data(repeating: 47, count: 65536)
        let resource = LocalFileMediaResource(fileId: 4421, size: Int64(bytes.count))
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: 4421),
            partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], videoCover: nil,
            immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(bytes.count),
            attributes: [], alternativeRepresentations: [])
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        try self.withFoundationPostbox({ box in
            let instance = box.jerkgramHistoryOwnerInstance
            _ = try XCTUnwrap(lifecycle.register(instance: instance, accountPeerId: peer.toInt64(), recordId: 101, testingEnvironment: false))
            defer { lifecycle.unregister(instance: instance) }
            box.mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
            let path = try XCTUnwrap(box.mediaBox.completedResourceStoragePath(resource))
            try self.firstFoundationValue(box.transaction { tx -> Void in
                tx.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                    peerId: peer, state: nil, invalidatedChannels: []))
                let user = TelegramUser(id: peer, accessHash: nil, firstName: "Owner", lastName: nil, username: nil,
                    phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                    storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                    subscriberCount: nil, verificationIconFileId: nil)
                updatePeersCustom(transaction: tx, peers: [user], update: { _, updated in updated })
                _ = tx.addMessages(album.map { item in
                    StoreMessage(id: item, customStableId: nil, globallyUniqueId: nil, groupingKey: 9922,
                        threadId: nil, timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [],
                        forwardInfo: nil, authorId: peer, text: "caption", attributes: [], media: [file])
                }, location: .UpperHistoryBlock)
            })
            try self.firstFoundationValue(box.transaction { tx -> Void in
                let history = JerkgramMessageHistory(transaction: tx, historyOptions: settings, mediaBox: box.mediaBox)
                XCTAssertEqual(history.retainedMessageIds(album), Set(album))
            })
            Postbox.sharedQueue.sync {}
            jerkgramAttachmentQueue.sync {}
            // Evict the synthetic source so a lookup in the normal cache cannot pass.
            try FileManager.default.removeItem(atPath: path)
        }, reopen: [{ box in
            let instance = box.jerkgramHistoryOwnerInstance
            _ = try XCTUnwrap(lifecycle.register(instance: instance, accountPeerId: peer.toInt64(), recordId: 101, testingEnvironment: false))
            defer { lifecycle.unregister(instance: instance) }
            let outgoing = EnqueueMessage.message(text: "reply", attributes: [], inlineStickers: [:],
                mediaReference: nil, threadId: nil,
                replyToMessageId: EngineMessageReplySubject(messageId: id, quote: nil, innerSubject: nil),
                replyToStoryId: nil, localGroupingKey: nil, correlationId: nil, bubbleUpEmojiOrStickersets: [])
            func replyPath() throws -> String? {
                return try self.firstFoundationValue(box.transaction { tx -> String? in
                    let resolved = portableDeletedReply(outgoing, options: settings, peerId: peer, transaction: tx,
                        mediaBox: box.mediaBox, language: "en")
                    guard case let .message(_, _, _, media, _, _, _, group, _, _) = resolved.first,
                          let file = media?.media as? TelegramMediaFile else {
                        XCTAssertTrue(resolved.rest.isEmpty)
                        return nil
                    }
                    XCTAssertNotNil(group)
                    XCTAssertEqual(resolved.rest.count, 1)
                    if let tail = resolved.rest.first, case let .message(body, _, _, other, _, reply, _, key, correlation, _) = tail {
                        XCTAssertEqual(key, group)
                        XCTAssertNil(correlation)
                        XCTAssertNil(reply)
                        XCTAssertTrue(body.isEmpty)
                        XCTAssertNotNil(other)
                    } else { XCTFail("Missing tail") }
                    return (file.resource as? LocalFileReferenceMediaResource)?.localFilePath
                })
            }
            let path = try XCTUnwrap(replyPath())
            XCTAssertEqual(MediaBoxContent.read(path: path), bytes)
            let fetch = try XCTUnwrap(JerkgramAttachmentFetch(postbox: box, accountPeerId: peer, path: path))
            XCTAssertTrue(fetch.isCurrent(path: path))
            XCTAssertNil(JerkgramAttachmentFetch(postbox: box, accountPeerId: PeerId(18124), path: path))
            // The archive goes through the reviewed Postbox rows. The
            // original cache file is no longer available on this reopen.
            func archiveFiles(complete: Bool = true) throws -> [JerkgramArchiveAttachment] {
                var files: [JerkgramArchiveAttachment] = []
                let ok = try self.firstFoundationValue(jerkgramCollectHistory(postbox: box, options: settings, allowed: { true }) { message, attribute in
                    guard let page = JerkgramArchiveAttachment.collect(postbox: box, options: settings, source: message,
                                                                       attribute: attribute) else { return false }
                    files.append(contentsOf: page)
                    return true
                })
                XCTAssertEqual(ok, complete)
                return files
            }
            let archived = try archiveFiles()
            let protected = MediaBoxContent.isProtected(path: path)
            XCTAssertEqual(archived.count, protected ? 0 : album.count)
            for entry in archived {
                XCTAssertEqual(entry.owner, peer.toInt64())
                XCTAssertTrue(entry.relativePath.hasSuffix(".bin"))
                var copy = Data()
                XCTAssertTrue(entry.stream(cancelled: { false }, consume: { copy.append($0) }))
                XCTAssertEqual(copy, bytes)
                XCTAssertFalse(entry.stream(cancelled: { true }, consume: { _ in XCTFail("Read after cancellation") }))
            }
            settings.set(.preserveDeletedMedia, enabled: false)
            XCTAssertTrue(try archiveFiles().isEmpty)
            XCTAssertNil(try replyPath())
            settings.set(.preserveDeletedMedia, enabled: true)
            for stale in archived {
                XCTAssertFalse(stale.stream(cancelled: { false }, consume: { _ in XCTFail("Reused a revoked selection") }))
            }
            XCTAssertEqual(try archiveFiles().count, archived.count)
            XCTAssertEqual(try replyPath(), path)
            try self.firstFoundationValue(box.transaction { tx -> Void in
                deleteMessagesInteractively(transaction: tx, stateManager: nil, postbox: box, messageIds: album,
                    type: .forLocalPeer, removeIfPossiblyDelivered: true, historyOptions: settings)
            })
            Postbox.sharedQueue.sync {}
            jerkgramAttachmentQueue.sync {}
            XCTAssertFalse(fetch.isCurrent(path: path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))

            // An explicit copy has no passive receipt. Both files were
            // committed under one message id and are absent from MediaBox.
            let destination = PeerId(18124)
            let local = MessageId(peerId: destination, namespace: Namespaces.Message.Cloud, id: 33)
            let second = LocalFileMediaResource(fileId: 4422, size: Int64(bytes.count))
            let other = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: 4422),
                partialReference: nil, resource: second, previewRepresentations: [], videoThumbnails: [], videoCover: nil,
                immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(bytes.count),
                attributes: [], alternativeRepresentations: [])
            let inputs = [bytes, Data(repeating: 71, count: bytes.count)]
            let digests = inputs.map { JerkgramConversationDigest.hex(Data(JerkgramConversationDigest.hex($0).utf8)) }
            var origin = JerkgramConversationOrigin(owner: peer.toInt64(), testing: false, id: local)
            for (r, checksum) in zip([resource, second], digests) {
                origin.add(resource: r.id.stringRepresentation, length: Int64(bytes.count), digest: checksum)
            }
            let marker = JerkgramMessageAttribute(originalText: nil, editHistoryTexts: [], editHistoryDates: [],
                isDeleted: true, deletedAt: 123, deletedObservedAtMs: 123000, isLocalHistoryCopy: true,
                localHistoryMedia: [file, other], localHistoryDigests: digests, localHistoryOrigin: origin.value)
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                let contact = TelegramUser(id: destination, accessHash: nil, firstName: "Example", lastName: nil, username: nil,
                    phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                    storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                    subscriberCount: nil, verificationIconFileId: nil)
                updatePeersCustom(transaction: transaction, peers: [contact], update: { _, updated in updated })
                transaction.updatePeerCachedData(peerIds: [destination], update: { _, _ in CachedUserData() })
                let saved = StoreMessage(id: local, customStableId: nil, globallyUniqueId: nil, groupingKey: nil,
                    threadId: nil, timestamp: 122, flags: [.Incoming], tags: [], globalTags: [], localTags: [],
                    forwardInfo: nil, authorId: destination, text: "saved", attributes: [marker], media: [file, other])
                _ = transaction.addMessages([saved], location: .UpperHistoryBlock)
                guard let row = transaction.getMessage(local) else { return XCTFail("Missing retained copy") }
                var index = JerkgramHistoryIndexBatch()
                XCTAssertTrue(index.admit(row, settings: settings, transaction: transaction))
                index.apply(in: transaction)
            })
            let folder = URL(fileURLWithPath: box.mediaBox.basePath).appendingPathComponent("jerkgram-deleted-media/18124_0_33")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let files = try [resource, second].map { original in
                folder.appendingPathComponent(try XCTUnwrap(JerkgramArchiveAttachment.leaf(
                    resource: original.id.stringRepresentation, image: false, filename: nil, mime: nil)))
            }
            for (file, data) in zip(files, inputs) { try data.write(to: file) }
            try Data([2]).write(to: folder.appendingPathComponent("not-in-index"))
            settings.set(.preserveDeletedMedia, enabled: false)
            let explicit = try archiveFiles()
            XCTAssertEqual(explicit.map(\.relativePath), files.map { "18124_0_33/" + $0.lastPathComponent })
            for (attachment, expected) in zip(explicit, inputs) {
                var content = Data()
                XCTAssertTrue(attachment.stream(cancelled: { false }, consume: { content.append($0) }))
                XCTAssertEqual(content, expected)
            }
            try inputs[0].write(to: files[1], options: .atomic)
            let damaged = try archiveFiles()
            let damagedLast = try XCTUnwrap(damaged.last)
            XCTAssertFalse(damagedLast.stream(cancelled: { false }, consume: { _ in }))
            try FileManager.default.removeItem(at: files[1])
            XCTAssertTrue(try archiveFiles(complete: false).isEmpty)
        }])
    }

    @MainActor
    func testRetainedExclusionIsLocalReadOnlyAndClearsOnRejoin() throws {
        let suite = "org.jerkgram.exclusion." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = PeerId(2288)
        let id = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(1234))
        let prefs = JerkgramRetentionPreferences(accountId: peer.toInt64(), defaults: defaults)
        prefs.setRetainedChats(true)
        func group(_ status: TelegramGroupMembership, flags: TelegramGroupFlags = []) -> TelegramGroup {
            TelegramGroup(id: id, title: "Test", photo: [], participantCount: 2, role: .member,
                membership: status, flags: flags, defaultBannedRights: nil, migrationReference: nil,
                creationDate: 1, version: 1)
        }
        let lifecycle = JerkgramLegacyProfileHistoryLifecycle.shared
        func register(_ box: Postbox) {
            _ = lifecycle.register(instance: box.jerkgramHistoryOwnerInstance, accountPeerId: peer.toInt64(), recordId: 3271,
                testingEnvironment: false, retainsExcluded: { prefs.state?.retainsExcluded(chat: $0) == true })
        }
        try self.withFoundationPostboxAndWriter({ box, openWriter in
            register(box)
            defer { lifecycle.unregister(instance: box.jerkgramHistoryOwnerInstance) }
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2, peerId: peer,
                    state: nil, invalidatedChannels: []))
                updatePeersCustom(transaction: transaction, peers: [group(.Member)], update: { _, updated in updated })
            })
            // Keep a live export open through rights changes in two different chats.
            let user = PeerId(2289)
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.updatePeerCachedData(peerIds: [user], update: { _, _ in CachedUserData() })
            })
            let key = PostboxViewKey.peerDataValidation(PeerDataValidation(peers: [id], cached: [user],
                peer: jerkgramCanCopyFromGroup, data: jerkgramCanCopyFromUser))
            let writer = try openWriter()
            let track = MessageId(peerId: id, namespace: Namespaces.Message.Cloud, id: 101)
            let live = PostboxViewKey.mediaAccess(messages: [track], cached: [user])
            let profile = PostboxViewKey.mediaAccess(messages: [], cached: [user])
            let events = [true, false, true, false].enumerated().map { index, value in
                self.expectation(description: "Copy admission \(index) = \(value)")
            }
            var position = 0
            var last: Bool?
            let subscription = box.combinedView(keys: [key, live, profile]).startStrict(next: { view in
                let allowed = (view.views[key] as? PeerDataValidationView)?.allowed
                guard last != allowed else { return }
                last = allowed
                guard position < events.count else { return XCTFail("Unexpected access change") }
                XCTAssertEqual(allowed, position.isMultiple(of: 2))
                for access in [live, profile] {
                    let snapshot = (view.views[access] as? MediaAccessView)?.snapshot
                    let cached = snapshot?.views[.cachedPeerData(peerId: user)] as? CachedPeerDataView
                    XCTAssertEqual((cached?.cachedPeerData as? CachedUserData)?.flags.contains(.myCopyProtectionEnabled), position == 1)
                }
                let media = (view.views[live] as? MediaAccessView)?.snapshot
                let groupView = media?.views[.basicPeer(id)] as? BasicPeerView
                XCTAssertEqual((groupView?.peer as? TelegramGroup)?.flags.contains(.copyProtectionEnabled), position == 3)
                let messages = media?.views[.messages([track])] as? MessagesView
                XCTAssertEqual(messages?.messages[track]?.text, position > 0 ? "media" : nil)
                let event = events[position]
                position += 1
                event.fulfill()
            })
            defer { subscription.dispose() }
            self.wait(for: [events[0]], timeout: 10)
            for (index, flags) in [CachedUserFlags.myCopyProtectionEnabled, CachedUserFlags()].enumerated() {
                try self.firstFoundationValue(writer.transaction { transaction -> Void in
                    if index == 0 {
                        let message = StoreMessage(id: track, customStableId: nil, globallyUniqueId: nil, groupingKey: nil,
                            threadId: nil, timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [],
                            forwardInfo: nil, authorId: peer, text: "media", attributes: [], media: [])
                        _ = transaction.addMessages([message], location: .UpperHistoryBlock)
                    }
                    transaction.updatePeerCachedData(peerIds: [user], update: { _, _ in CachedUserData().withUpdatedFlags(flags) })
                })
                // Reading with the original handle must observe the external
                // version and publish the permission change to the live picker.
                try self.firstFoundationValue(box.transaction { transaction -> Void in
                    XCTAssertEqual(jerkgramPermitsConversationCopy(transaction: transaction, peer: user, owner: peer), flags.isEmpty)
                })
                self.wait(for: [events[index + 1]], timeout: 10)
            }
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                updatePeersCustom(transaction: transaction, peers: [group(.Member, flags: [.copyProtectionEnabled])],
                    update: { _, updated in updated })
            })
            self.wait(for: [events[3]], timeout: 10)
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                XCTAssertFalse(jerkgramPermitsConversationCopy(transaction: transaction, peer: id, owner: peer))
            })
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                updatePeersCustom(transaction: transaction, peers: [group(.Removed)], update: { _, updated in updated })
                XCTAssertTrue(jerkgramIsRetainedExcludedChat(transaction.getPeer(id)))
            })
        }, reopen: [{ box in
            prefs.setRetainedChats(false)
            register(box)
            defer { lifecycle.unregister(instance: box.jerkgramHistoryOwnerInstance) }
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                guard let stored = transaction.getPeer(id) as? TelegramGroup else { return XCTFail("Missing group") }
                XCTAssertEqual(stored.membership, .Removed)
                XCTAssertTrue(stored.flags.contains(.copyProtectionEnabled))
                XCTAssertFalse(canSendMessagesToPeer(EnginePeer(stored)))
                XCTAssertFalse(canSendReactionsToPeer(EnginePeer(stored)))
                XCTAssertFalse(peerKeepsReadState(stored))
                XCTAssertFalse(shouldExcludePeerFromChatList(transaction: transaction, peerId: id))
                updatePeersCustom(transaction: transaction, peers: [group(.Removed)], update: { _, updated in updated })
                XCTAssertTrue(jerkgramIsRetainedExcludedChat(transaction.getPeer(id)))
                updatePeersCustom(transaction: transaction, peers: [group(.Member)], update: { _, updated in updated })
                XCTAssertFalse(jerkgramIsRetainedExcludedChat(transaction.getPeer(id)))
                updatePeersCustom(transaction: transaction, peers: [group(.Removed)], update: { _, updated in updated })
                XCTAssertFalse(jerkgramIsRetainedExcludedChat(transaction.getPeer(id)))
                XCTAssertTrue(shouldExcludePeerFromChatList(transaction: transaction, peerId: id))
            })
        }])
    }

    func testUndatedOrMisalignedHistoryNeverExpires() {
        let original = JerkgramMessageAttribute(originalText: "legacy", editHistoryTexts: ["legacy"],
            editHistoryDates: ["3"], isDeleted: true, deletedAt: 4, deletedObservedAtMs: 1)
        let next = original.withAddedEditVersion(text: "other", date: 5, observedAtMs: 6)
        XCTAssertTrue(next === original)
        guard case .unchanged = jerkgramNativeHistoryExpiry(next, duration: .days7, nowMs: Int64.max) else {
            return XCTFail("Unknown provenance must survive retention")
        }
    }
}
