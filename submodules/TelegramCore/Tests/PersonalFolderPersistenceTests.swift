import Foundation
import Postbox
import SwiftSignalKit
import XCTest
@testable import TelegramCore
#if JERKGRAM_PERF_AUDIT && canImport(SettingsUI)
@testable import SettingsUI
#endif

// PreferencesEntry uses a keyed Postbox object even for an unknown format.
// A top-level Swift String traps in singleValueContainer before the test runs.
private struct UnknownAppearanceFixture: Encodable {
    let laterSchema: Int32
}

final class PersonalFolderPersistenceTests: XCTestCase {
    func testHistoryClearedPlaceholderCannotRestorePersonalTagLinks() {
        let placeholder = TelegramMediaAction(action: .historyCleared)
        XCTAssertNil(placeholder.id)
        XCTAssertTrue(isPersonalTagPlaceholder(placeholder))
        XCTAssertFalse(isPersonalTagPlaceholder(TelegramMediaAction(action: .historyScreenshot)))
    }

    func testNativeWritersPreserveUnsupportedFolderBlock() throws {
        let folder = WireFolder(titleWithEntities: WireTitle(entities: [WireEntity(_rawValue: 99)]))
        let input = Stored(jerkgramLocalFolders: [folder], jerkgramVisibleFolderOrder: [0, -2, 8], jerkgramLocalFoldersVersion: nil)
        try self.withFoundationPostbox { postbox in
            try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { _ in PreferencesEntry(input) })
                _ = updateChatListFiltersState(transaction: transaction) { state in
                    var updated = state
                    updated.filters.append(self.folder(8))
                    updated.remoteFilters = updated.filters
                    return updated
                }
            })
            try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                _internal_updateChatListFiltersInteractively(transaction: transaction) { visible in
                    XCTAssertEqual(visible.map(\.id), [0, 8])
                    return visible + [self.folder(9)]
                }
            })
            let rows = try self.firstFoundationValue(_internal_updateChatListFiltersInteractively(postbox: postbox) { visible in
                visible + [self.folder(10)]
            })
            XCTAssertEqual(rows.map(\.id), [0, 8, 9, 10])
            let done = self.expectation(description: "display tags")
            let token = _internal_updateChatListFiltersDisplayTagsInteractively(postbox: postbox, displayTags: true)
                .start(completed: { done.fulfill() })
            defer { token.dispose() }
            self.wait(for: [done], timeout: 15)
            let entry = try self.firstFoundationValue(postbox.transaction { $0.getPreferencesEntry(key: PreferencesKeys.chatListFilters) })
            let state = try XCTUnwrap(ChatListFiltersState.editable(entry))
            XCTAssertTrue(state.displayTags)
            XCTAssertFalse(state.canReplacePersonalFolders)
            XCTAssertEqual(state.remoteFilters?.map(\.id), [0, 8])
            XCTAssertEqual(state.visibleFilters.map(\.id), [0, 8, 9, 10])
            let saved = try XCTUnwrap(entry?.get(Stored<[WireFolder]>.self))
            XCTAssertEqual(saved.jerkgramLocalFolders, input.jerkgramLocalFolders)
            XCTAssertEqual(saved.jerkgramVisibleFolderOrder, input.jerkgramVisibleFolderOrder)
        }
    }

    // Keep the 0 and 10,000 endpoints independent. The middle series grows
    // the catalogue and probes both a cleared marker and an absent message.
    func testNativeTagTransactionsResolveMessagesAndMeasureQueue() throws {
        for sizes in [[0], [1, 16, 128, 1_000], [10_000]] {
            try self.withFoundationPostbox { postbox in
                let owner = PeerId(9)
                let tag = "00000000-0000-0000-0000-000000000001"
                var expected = 0
                for size in sizes {
                    let base = size * 10
                    let probes = sizes.count == 1 ? 0 : 2
                    let messages = (0 ..< size + probes / 2).map { offset -> StoreMessage in
                        let id = MessageId(peerId: owner, namespace: Namespaces.Message.Cloud, id: Int32(base + offset + 1))
                        let media: [Media] = offset == size ? [TelegramMediaAction(action: .historyCleared)] : []
                        return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil,
                            threadId: size == 10_000 ? 1 : nil, timestamp: 100 + id.id, flags: [.Incoming], tags: [],
                            globalTags: [], localTags: [], forwardInfo: nil, authorId: owner, text: "A", attributes: [], media: media)
                    }
                    try self.firstFoundationValue(postbox.transaction { transaction -> Void in
                        _ = transaction.addMessages(messages, location: .UpperHistoryBlock)
                    })
                    let links: [[String: Any]] = (0 ..< size + probes).reversed().map {
                        ["tagId": tag, "messageId": base + $0 + 1, "timestamp": 1]
                    }
                    let wire: [String: Any] = ["schema": 1, "peer": 9, "testing": false,
                                               "tags": [["id": tag, "name": "A"]], "memberships": links]
                    let bytes = try JSONSerialization.data(withJSONObject: wire)
                    let payload = try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(bytes))
                    func measure(_ preview: PersonalTagMerge?) throws -> PersonalTagMerge {
                        let result = Atomic<Swift.Result<PersonalTagMerge, Error>?>(value: nil)
                        let end = Atomic<UInt64>(value: 0)
                        func timed(_ run: () throws -> PersonalTagMerge) -> UInt64? {
                            let start = DispatchTime.now().uptimeNanoseconds
                            let outcome = Swift.Result { try run() }
                            let finished = DispatchTime.now().uptimeNanoseconds
                            _ = result.swap(outcome)
                            _ = end.swap(finished)
                            guard case .success = outcome else { return nil }
                            return finished - start
                        }
                        let request: Signal<UInt64?, NoError>
                        if let preview {
                            request = postbox.personalImport(allowed: { true }) { transaction in
                                timed {
                                    try transaction.mergePersonalTagMetadata(owner: owner, payload: payload, over: preview,
                                        excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true })
                                }
                            }
                        } else {
                            request = postbox.transaction { transaction in
                                timed {
                                    try transaction.mergePersonalTagMetadata(owner: owner, payload: payload,
                                        excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true })
                                }
                            }
                        }
                        let body = Atomic<UInt64?>(value: nil)
                        let token = request.start(next: { _ = body.swap($0) })
                        defer { token.dispose() }
                        let queued = DispatchTime.now().uptimeNanoseconds
                        let began = try self.firstFoundationValue(postbox.transaction { _ in DispatchTime.now().uptimeNanoseconds })
                        XCTAssertGreaterThanOrEqual(began, end.with { $0 })
                        let plan = try XCTUnwrap(result.with { $0 }).get()
                        let elapsed = try XCTUnwrap(body.with { $0 })
                        // Buffered stdout split a measurement across two XCTest events.
                        let phase = preview == nil ? "preview" : "apply"
                        let sample = "personal-tag-postbox \(phase) \(size) body_ns \(elapsed) queue_ns \(began - queued)\n"
                        FileHandle.standardError.write(Data(sample.utf8))
                        return plan
                    }
                    let preview = try measure(nil)
                    XCTAssertEqual(preview.links, size)
                    XCTAssertEqual(preview.unavailable, probes)
                    XCTAssertEqual(try measure(preview), preview)
                    expected += size
                    let count = try self.firstFoundationValue(postbox.transaction { transaction in
                        try? transaction.personalTagInventory(owner: owner).links
                    })
                    XCTAssertEqual(count, expected)
                }
            }
        }
    }

    private struct SavedMessages {
        let owner: PeerId
        let ids: [Int32] = [11, 12, 13]

        func key(_ id: Int32) -> MessageId {
            MessageId(peerId: self.owner, namespace: Namespaces.Message.Cloud, id: id)
        }

        func message(_ id: Int32) -> StoreMessage {
            StoreMessage(id: self.key(id), customStableId: nil, globallyUniqueId: nil, groupingKey: nil,
                threadId: id == 13 ? nil : Int64(id), timestamp: 100 + id, flags: [], tags: [], globalTags: [],
                localTags: [], forwardInfo: nil, authorId: self.owner, text: "saved", attributes: [], media: [])
        }

        func payload(_ ids: [Int32]) throws -> PersonalTagPayload {
            let tag = "00000000-0000-0000-0000-000000000001"
            let links: [[String: Any]] = ids.map { id in
                var value: [String: Any] = ["tagId": tag, "messageId": id, "timestamp": 100 + id]
                if id != 13 { value["threadId"] = id }
                return value
            }
            let wire: [String: Any] = ["schema": 1, "peer": self.owner.toInt64(), "testing": false,
                "tags": [["id": tag, "name": "A"]], "memberships": links]
            return try JSONDecoder().decode(PersonalTagPayload.self, from: JSONEncoder().encode(JSONSerialization.data(withJSONObject: wire)))
        }

        func checkExport(_ transaction: Transaction, _ ids: [Int32]) throws {
            let inventory = try transaction.personalTagInventory(owner: self.owner)
            XCTAssertEqual(inventory.count, 1)
            XCTAssertEqual(inventory.links, ids.count)
            var cursor = PersonalTagExport(matching: inventory)
            // exportPersonalTagPage validates each relation in both directions
            // and verifies all timestamp, thread and per-tag counts.
            let page = try XCTUnwrap(transaction.exportPersonalTagPage(owner: self.owner, cursor: &cursor,
                excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true }))
            XCTAssertEqual(page, try self.payload(ids))
        }

        func restore(_ transaction: Transaction, _ ids: [Int32]) throws {
            _ = transaction.addMessages(ids.map(self.message), location: .Random)
            let input = try self.payload(self.ids)
            let preview = try transaction.mergePersonalTagMetadata(owner: self.owner, payload: input,
                excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true })
            XCTAssertEqual(preview.links, ids.count)
            XCTAssertEqual(preview.unavailable, 0)
            let applied = try transaction.mergePersonalTagMetadata(owner: self.owner, payload: input, over: preview,
                excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true })
            XCTAssertEqual(applied, preview)
        }

        func addUser(_ transaction: Transaction) {
            let user = TelegramUser(id: self.owner, accessHash: nil, firstName: "Owner", lastName: nil, username: nil,
                phone: nil, photo: [], botInfo: nil, restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [],
                storiesHidden: nil, nameColor: nil, backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil,
                subscriberCount: nil, verificationIconFileId: nil)
            updatePeersCustom(transaction: transaction, peers: [user], update: { _, updated in updated })
        }

        func seed(_ transaction: Transaction) throws {
            transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                peerId: self.owner, state: nil, invalidatedChannels: []))
            self.addUser(transaction)
            try self.restore(transaction, self.ids)
        }
    }

    private func savedTransaction(_ postbox: Postbox, _ run: @escaping (Transaction) throws -> Void) throws {
        try self.firstFoundationValue(postbox.transaction { transaction in
            Swift.Result { try run(transaction) }
        }).get()
    }

    func testSavedTagsUseTheImportedCatalogueAndSurviveRejectedEdits() throws {
        let saved = SavedMessages(owner: PeerId(9))
        let imported = "00000000-0000-0000-0000-000000000001"
        var secondId = ""
        func edit(_ box: Postbox, _ change: LocalSavedTagsEdit) throws -> (LocalSavedTag?, Int64)? {
            try self.firstFoundationValue(box.personalImport(allowed: { true }) { transaction -> (LocalSavedTag?, Int64)? in
                try? transaction.editLocalSavedTags(owner: saved.owner, edit: change,
                    excluding: isPersonalTagPlaceholder, allowed: { true })
            })
        }
        try self.withFoundationPostbox({ box in
            let organization = PersonalOrganizationStore(postbox: box, id: AccountRecordId(rawValue: 1), peerId: saved.owner, testingEnvironment: false)
            try self.savedTransaction(box) { transaction in
                transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                    peerId: saved.owner, state: nil, invalidatedChannels: []))
                saved.addUser(transaction)
            }
            let initial = try XCTUnwrap(self.firstFoundationValue(organization.personalOrganizationPreview(
                folders: nil, tags: nil, allowed: { true })))
            let empty = try XCTUnwrap(self.firstFoundationValue(organization.confirmPersonalExport(initial, allowed: { true })))
            XCTAssertEqual(empty.tags.count, 0)
            XCTAssertEqual(empty.tags.links, 0)
            XCTAssertEqual(empty.folders.count, 0)
            try self.savedTransaction(box) { transaction in
                try saved.restore(transaction, saved.ids)
                try saved.checkExport(transaction, saved.ids)
            }
            XCTAssertNil(try self.firstFoundationValue(organization.confirmPersonalExport(initial, allowed: { true })))
            let beforeFolder = try XCTUnwrap(self.firstFoundationValue(organization.personalOrganizationPreview(
                folders: nil, tags: nil, allowed: { true })))
            try self.savedTransaction(box) { transaction in
                var state = ChatListFiltersState.default
                state.filters = [.allChats, self.folder(2)]
                guard case let .filter(_, title, _, data) = self.folder(-2) else { return XCTFail() }
                XCTAssertNotNil(state.appendPersonalFolder(title: title, data: data, limit: 1))
                transaction.setPreferencesEntry(key: PreferencesKeys.chatListFilters, value: try XCTUnwrap(PreferencesEntry(state)))
            }
            XCTAssertNil(try self.firstFoundationValue(organization.confirmPersonalExport(beforeFolder, allowed: { true })))
            let replacement = try XCTUnwrap(self.firstFoundationValue(organization.personalOrganizationPreview(
                folders: empty.folders, tags: empty.tags, allowed: { true })))
            XCTAssertEqual(replacement.folders.count, 1)
            let receipt = try XCTUnwrap(self.firstFoundationValue(organization.restorePersonalOrganization(replacement,
                operation: UUID(), manifestSHA256: String(repeating: "6", count: 64), keys: [], settingsValues: [],
                settingsDigest: Data(repeating: 1, count: 32), allowed: { true })))
            XCTAssertTrue(receipt.foldersApplied)
            try self.savedTransaction(box) { transaction in
                let state = try XCTUnwrap(ChatListFiltersState.editable(transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)))
                XCTAssertEqual(state.visibleFilters.map(\.id), [0, 2])
                try saved.checkExport(transaction, saved.ids)
            }
            secondId = try XCTUnwrap(edit(box, .create("Second"))?.0?.id)
            let ids = saved.ids.map { saved.key($0) }
            let revision = try XCTUnwrap(edit(box, .assign(secondId, ids, true))?.1)
            XCTAssertEqual(try edit(box, .assign(secondId, ids, true))?.1, revision)
            XCTAssertNil(try edit(box, .assign(secondId, [SavedMessages(owner: PeerId(10)).key(11)], false)))
            XCTAssertNil(try edit(box, .assign(secondId, [saved.key(1000)], true)))
            #if JERKGRAM_PERF_AUDIT
            box.failNextPersonalImportForTesting(.commit)
            XCTAssertNil(try edit(box, .delete(imported)))
            #endif
            try self.savedTransaction(box) { transaction in
                let page = try transaction.localSavedTagsPage(selfPeerId: saved.owner, tagId: imported,
                    cursor: nil, direction: .earlier, limit: 2).get()
                XCTAssertEqual(page.revision, revision)
                XCTAssertEqual(page.messages.map { $0.id.id }, [13, 12])
                XCTAssertNotNil(page.earlier)
                let links = try transaction.localSavedTagsForMessages(selfPeerId: saved.owner, ids: [11, 12, 13]).get()
                XCTAssertEqual(Set(links[12] ?? []), Set([imported, secondId]))
            }
            XCTAssertNotNil(try edit(box, .delete(secondId)))
        }, reopen: [{ box in
            try self.savedTransaction(box) { transaction in
                try saved.checkExport(transaction, saved.ids)
                let catalogue = try transaction.localSavedTagsCatalogue(selfPeerId: saved.owner).get()
                XCTAssertEqual(catalogue.tags.map(\.id), [imported])
                XCTAssertEqual(catalogue.totalMembershipCount, 3)
            }
        }])
    }

    func testSavedChatRemovalAndClearsReopenWithExactSurvivors() throws {
        let saved = SavedMessages(owner: PeerId(9))
        let other = SavedMessages(owner: PeerId(10))
        enum Route: CaseIterable { case single, batch, undo, all, interval, thread, scheduled, unrelated }
        for route in Route.allCases {
            let remaining: [Int32]
            switch route {
            case .single, .batch, .all: remaining = []
            case .interval: remaining = [11, 13]
            case .thread: remaining = [12, 13]
            case .undo, .scheduled, .unrelated: remaining = saved.ids
            }
            let removed = saved.ids.filter { !remaining.contains($0) }
            try self.withFoundationPostbox({ postbox in
                try self.savedTransaction(postbox) { transaction in
                    try saved.seed(transaction)
                    other.addUser(transaction)
                    _ = transaction.addMessages([other.message(81)], location: .Random)
                }
                try self.savedTransaction(postbox) { try saved.checkExport($0, saved.ids) }
                // Both chat lists subscribe to this same engine command on
                // commit. Undo never starts a deletion transaction.
                switch route {
                case .single, .undo, .unrelated:
                    let command = _internal_removePeerChat(postbox: postbox, accountPeerId: saved.owner,
                        peerId: route == .unrelated ? other.owner : saved.owner, reportChatSpam: false, deleteGloballyIfPossible: true)
                    if route != .undo { try self.firstFoundationValue(command) }
                case .batch:
                    let done = self.expectation(description: "removePeerChats committed")
                    let token = _internal_removePeerChats(postbox: postbox, accountPeerId: saved.owner,
                        peerIds: [other.owner, saved.owner]).start(completed: { done.fulfill() })
                    defer { token.dispose() }
                    self.wait(for: [done], timeout: 30)
                case .interval:
                    try self.firstFoundationValue(_internal_clearHistoryInRangeInteractively(postbox: postbox,
                        peerId: saved.owner, threadId: nil, minTimestamp: 112, maxTimestamp: 112, type: .forEveryone))
                case .all, .thread, .scheduled:
                    try self.firstFoundationValue(_internal_clearHistoryInteractively(postbox: postbox, peerId: saved.owner,
                        threadId: route == .thread ? 11 : nil, type: route == .scheduled ? .scheduledMessages : .forEveryone))
                }
            }, reopen: [{ postbox in
                try self.savedTransaction(postbox) { transaction in
                    try saved.checkExport(transaction, remaining)
                    XCTAssertEqual(transaction.messageExists(id: other.key(81)), route != .batch && route != .unrelated)
                    var hasRemoval = false
                    transaction.operationLogEnumerateEntries(peerId: saved.owner, tag: OperationLogTags.CloudChatRemoveMessages) { entry in
                        hasRemoval = hasRemoval || entry.contents is CloudChatRemoveChatOperation
                        return true
                    }
                    XCTAssertEqual(hasRemoval, route == .single || route == .batch)
                    for id in removed {
                        if route == .all && id == 13 {
                            let placeholder = try XCTUnwrap(transaction.getMessage(saved.key(id)))
                            XCTAssertTrue(placeholder.media.contains(where: isPersonalTagPlaceholder))
                        } else {
                            XCTAssertFalse(transaction.messageExists(id: saved.key(id)))
                        }
                    }
                    // A subsequent attributed deletion is idempotent.
                    let original = try transaction.personalTagInventory(owner: saved.owner)
                    pruneDeletedSavedMessageLinks(transaction: transaction, ids: removed.map(saved.key))
                    XCTAssertEqual(try transaction.personalTagInventory(owner: saved.owner), original)
                }
                if !removed.isEmpty {
                    try self.savedTransaction(postbox) { transaction in
                        // Restoring identical keys would fail if clearing had
                        // left an orphaned reverse, time or thread index.
                        if route == .all { transaction.deleteMessages([saved.key(13)], forEachMedia: nil) }
                        try saved.restore(transaction, removed)
                    }
                    try self.savedTransaction(postbox) { try saved.checkExport($0, saved.ids) }
                    if route == .single || route == .batch {
                        // The outbox repeats a local clear after the RPC.
                        // Exercise that exact path with fresh local rows.
                        try self.savedTransaction(postbox) { transaction in
                            _internal_clearHistory(transaction: transaction, mediaBox: postbox.mediaBox,
                                peerId: saved.owner, threadId: nil, namespaces: .not(Namespaces.Message.allNonRegular))
                        }
                        try self.savedTransaction(postbox) { try saved.checkExport($0, []) }
                    }
                }
            }])
        }
    }

    func testSavedChatRemovalPreservesUnattributedLinksAndOtherAccount() throws {
        let saved = SavedMessages(owner: PeerId(9))
        let other = SavedMessages(owner: PeerId(10))
        try self.withFoundationPostbox({ second in
            try self.savedTransaction(second, other.seed)
            try self.withFoundationPostbox({ postbox in
                try self.savedTransaction(postbox, saved.seed)
                // Model a pre-existing hole. No deletion was attributed to
                // this account, so the subsequent clear must keep this link.
                try self.savedTransaction(postbox) { $0.deleteMessages([saved.key(12)], forEachMedia: nil) }
                try self.firstFoundationValue(_internal_removePeerChat(postbox: postbox, accountPeerId: saved.owner,
                    peerId: saved.owner, reportChatSpam: false, deleteGloballyIfPossible: true))
            }, reopen: [{ postbox in
                try self.savedTransaction(postbox) { transaction in
                    let inventory = try transaction.personalTagInventory(owner: saved.owner)
                    XCTAssertEqual(inventory.links, 1)
                    var cursor = PersonalTagExport(matching: inventory)
                    XCTAssertThrowsError(try transaction.exportPersonalTagPage(owner: saved.owner, cursor: &cursor,
                        excludingEmbeddedMedia: isPersonalTagPlaceholder, allowed: { true }))
                    _ = transaction.addMessages([saved.message(12)], location: .Random)
                }
                try self.savedTransaction(postbox) { try saved.checkExport($0, [12]) }
                try self.savedTransaction(postbox) { transaction in
                    transaction.deleteMessages([saved.key(12)], forEachMedia: nil)
                    pruneDeletedSavedMessageLinks(transaction: transaction, ids: [other.key(12)])
                    XCTAssertEqual(try transaction.personalTagInventory(owner: saved.owner).links, 1)
                    pruneDeletedSavedMessageLinks(transaction: transaction, ids: [saved.key(12)])
                }
            }, { postbox in
                try self.savedTransaction(postbox) { try saved.checkExport($0, []) }
            }])
        }, reopen: [{ second in
            try self.savedTransaction(second) { try other.checkExport($0, other.ids) }
        }])

        for testing in [true, false] {
            let active = testing ? saved.owner : other.owner
            try self.withFoundationPostbox({ postbox in
                try self.savedTransaction(postbox) { transaction in
                    try saved.seed(transaction)
                    transaction.setState(AuthorizedAccountState(isTestingEnvironment: testing, masterDatacenterId: 2,
                        peerId: active, state: nil, invalidatedChannels: []))
                }
                try self.firstFoundationValue(_internal_removePeerChat(postbox: postbox, accountPeerId: active,
                    peerId: saved.owner, reportChatSpam: false))
            }, reopen: [{ postbox in
                try self.savedTransaction(postbox) { transaction in
                    XCTAssertEqual(try transaction.personalTagInventory(owner: saved.owner).links, saved.ids.count)
                    XCTAssertTrue(saved.ids.allSatisfy { !transaction.messageExists(id: saved.key($0)) })
                    _ = transaction.addMessages(saved.ids.map(saved.message), location: .Random)
                    try saved.checkExport(transaction, saved.ids)
                }
            }])
        }
    }

    func testCreatingEditingAndReopeningAtCloudLimitUsesOnlyTheOwningPostbox() throws {
        let account = SavedMessages(owner: PeerId(9))
        let limits = UserLimitsConfiguration(appConfiguration: .defaultValue, isPremium: false)
        let native: [ChatListFilter] = [.allChats] + (0 ..< limits.maxFoldersCount).map { self.folder(2 + $0) }
        guard case let .filter(_, title, _, data) = self.folder(-2) else { return XCTFail() }
        let renamed = ChatFolderTitle(text: "Edited", entities: [], enableAnimations: true)
        func store(_ postbox: Postbox, owner: PeerId) -> PersonalOrganizationStore {
            return PersonalOrganizationStore(postbox: postbox, id: AccountRecordId(rawValue: 1), peerId: owner, testingEnvironment: false)
        }
        var saved: [ChatListFilter] = []
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.setState(AuthorizedAccountState(isTestingEnvironment: false, masterDatacenterId: 2,
                    peerId: account.owner, state: nil, invalidatedChannels: []))
                account.addUser(transaction)
                var state = ChatListFiltersState.default
                state.filters = native
                state.remoteFilters = native
                transaction.updatePreferencesEntry(key: PreferencesKeys.chatListFilters, { _ in PreferencesEntry(state) })
            })
            let wrong = store(box, owner: PeerId(10))
            XCTAssertNil(try self.firstFoundationValue(wrong.saveFolder(original: nil, title: title, data: data)))
            let owner = store(box, owner: account.owner)
            let created = try XCTUnwrap(self.firstFoundationValue(owner.saveFolder(original: nil, title: title, data: data)))
            XCTAssertEqual(Array(created.dropLast()), native)
            let original = try XCTUnwrap(created.last)
            XCTAssertTrue(original.isPersonalFolder)
            saved = try XCTUnwrap(self.firstFoundationValue(owner.saveFolder(original: original, title: renamed, data: data)))
            XCTAssertEqual(saved.last, .filter(id: original.id, title: renamed, emoticon: nil, data: data))
            XCTAssertNil(try self.firstFoundationValue(owner.saveFolder(original: original, title: title, data: data)))
        }, reopen: [{ box in
            let state = try XCTUnwrap(self.firstFoundationValue(box.transaction { transaction in
                transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)?.get(ChatListFiltersState.self)
            }))
            XCTAssertEqual(state.visibleFilters, saved)
            XCTAssertEqual(state.filters, native)
            XCTAssertEqual(state.remoteFilters, native)
        }])
    }

    private func folder(_ id: Int32, shared: Bool = false) -> ChatListFilter {
        let data = ChatListFilterData(isShared: shared, hasSharedLinks: false, categories: [], excludeMuted: false, excludeRead: false, excludeArchived: false, includePeers: ChatListFilterIncludePeers(), excludePeers: [], color: nil)
        return .filter(id: id, title: ChatFolderTitle(text: "Моя 📁", entities: [], enableAnimations: true), emoticon: nil, data: data)
    }

    private struct Stored<Value: Codable>: Codable {
        var filters: [ChatListFilter] = [.allChats]
        let jerkgramLocalFolders: Value
        let jerkgramVisibleFolderOrder: [Int32]
        let jerkgramLocalFoldersVersion: Int32?
    }

    private struct WirePack: Codable, Equatable {
        var r: Int32 = 5
        var future: Int32?
    }

    private struct WireEntity: Codable, Equatable {
        var _rawValue: Int32? = 6
        var start: Int32? = 0
        var end: Int32? = 1
        var s: WirePack?
        var f: Int64?
        var date: Int32?
        var format: Int32?
        var future: Int32?
    }

    private struct WireTitle: Codable, Equatable {
        var text = "A"
        var entities: [WireEntity] = []
        var future: Int32?
    }

    private struct WireFolder: Codable, Equatable {
        var id: Int32 = -2
        var titleWithEntities: WireTitle? = WireTitle()
        var title: String?
        var categories: Int32 = 1
        var excludeMuted: Int32 = 0
        var excludeRead: Int32 = 0
        var excludeArchived: Int32 = 0
        var includePeers: [Int64] = [7]
        var pinnedPeers: [Int64] = []
        var excludePeers: [Int64] = []
        var future: Int32?
    }

    private func cloudRewrite(_ item: WireFolder, editable: Bool = false, version: Int32? = nil,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let input = Stored(jerkgramLocalFolders: [item], jerkgramVisibleFolderOrder: [0, -2, 8, -2], jerkgramLocalFoldersVersion: version)
        var entry = try XCTUnwrap(PreferencesEntry(input))
        let wire = PostboxEncoder()
        wire.encode(input.jerkgramLocalFolders, forKey: "jerkgramLocalFolders")
        wire.encode(input.jerkgramVisibleFolderOrder, forKey: "jerkgramVisibleFolderOrder")
        XCTAssertNotNil(entry.data.range(of: wire.makeData()), file: file, line: line)
        for id: Int32 in [8, 9] {
            var state = try XCTUnwrap(ChatListFiltersState.editable(entry), file: file, line: line)
            XCTAssertEqual(state.canReplacePersonalFolders, editable, file: file, line: line)
            XCTAssertEqual(state.personalFolders != nil, editable, file: file, line: line)
            if id == 8 {
                state.filters.append(self.folder(id))
            } else {
                if !editable {
                    XCTAssertFalse(state.applyVisible([.allChats, self.folder(-2)]), file: file, line: line)
                    state.assignMissingFolderColors { PeerNameColor(rawValue: 3) }
                }
                var visible = state.visibleFilters
                visible[1] = self.folder(id)
                XCTAssertTrue(state.applyVisible(visible), file: file, line: line)
            }
            state.normalize()
            entry = try XCTUnwrap(PreferencesEntry(state), file: file, line: line)
            let saved = try XCTUnwrap(entry.get(Stored<[WireFolder]>.self), file: file, line: line)
            XCTAssertEqual(saved.filters, [.allChats, self.folder(id)], file: file, line: line)
            XCTAssertEqual(saved.jerkgramLocalFolders, [item], file: file, line: line)
            XCTAssertEqual(saved.jerkgramVisibleFolderOrder, input.jerkgramVisibleFolderOrder, file: file, line: line)
            XCTAssertEqual(saved.jerkgramLocalFoldersVersion, version, file: file, line: line)
            XCTAssertNotNil(entry.data.range(of: wire.makeData()), file: file, line: line)
        }
    }

    func testCloudEditPreservesUnknownNestedEntity() throws {
        try self.cloudRewrite(WireFolder(titleWithEntities: WireTitle(entities: [WireEntity(_rawValue: 99)])))
    }

    func testCloudEditPreservesNoncanonicalFlags() throws {
        try self.cloudRewrite(WireFolder(excludeMuted: 2))
        try self.cloudRewrite(WireFolder(excludeRead: -1))
        try self.cloudRewrite(WireFolder(excludeArchived: 2))
    }

    func testCloudEditPreservesExtensionsAndIncompletePayloads() throws {
        try self.cloudRewrite(WireFolder(), editable: true)
        try self.cloudRewrite(WireFolder(), version: 3)
        try self.cloudRewrite(WireFolder(titleWithEntities: nil, title: "Old"), editable: true)
        try self.cloudRewrite(WireFolder(titleWithEntities: WireTitle(entities: [WireEntity()])), editable: true)
        try self.cloudRewrite(WireFolder(titleWithEntities: WireTitle(future: 9)))
        try self.cloudRewrite(WireFolder(title: "Both"))
        try self.cloudRewrite(WireFolder(titleWithEntities: nil))
        try self.cloudRewrite(WireFolder(future: 8))
        try self.cloudRewrite(WireFolder(categories: 1 << 9))
        try self.cloudRewrite(WireFolder(includePeers: [Int64.max]))
        try self.cloudRewrite(WireFolder(id: 5, titleWithEntities: WireTitle(entities: [WireEntity(_rawValue: 18, s: WirePack(r: 9), f: 1)])))
        for entity in [WireEntity(_rawValue: nil), WireEntity(start: nil), WireEntity(end: nil),
                       WireEntity(start: -1), WireEntity(end: 0), WireEntity(end: 2),
                       WireEntity(_rawValue: 0), WireEntity(_rawValue: 10), WireEntity(_rawValue: 11),
                       WireEntity(_rawValue: Int32.max), WireEntity(future: 3), WireEntity(date: 5),
                       WireEntity(_rawValue: 19, date: 1, format: 6),
                       WireEntity(_rawValue: 18, s: WirePack(future: 8), f: 10)] {
            try self.cloudRewrite(WireFolder(titleWithEntities: WireTitle(entities: [entity])))
        }
    }

    func testLocalEditsOnlyReplaceOwnedFields() throws {
        struct Legacy: Codable {
            var filters: [ChatListFilter] = [.allChats]
            var jerkgramLocalFolders = [WireFolder(titleWithEntities: nil, title: "Old")]
            var jerkgramVisibleFolderOrder: [Int32]?
            var jerkgramFuture: Int32?
            var futureNative: Int32 = 37
        }
        let input = Legacy()
        var state = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(input)))
        let untouched = try XCTUnwrap(PreferencesEntry(state)?.get(Legacy.self))
        XCTAssertNil(untouched.jerkgramVisibleFolderOrder)
        XCTAssertEqual(untouched.jerkgramLocalFolders, input.jerkgramLocalFolders)
        let personal = try XCTUnwrap(state.personalFolders?.folders.first)
        XCTAssertFalse(state.applyVisible([personal, .allChats]))
        let reordered = try XCTUnwrap(PreferencesEntry(state)?.get(Legacy.self))
        XCTAssertEqual(reordered.jerkgramVisibleFolderOrder, [-2, 0])
        XCTAssertEqual(reordered.jerkgramLocalFolders, input.jerkgramLocalFolders)
        XCTAssertFalse(state.applyVisible([self.folder(-2), .allChats]))
        let edited = try XCTUnwrap(PreferencesEntry(state))
        XCTAssertEqual(ChatListFiltersState.editable(edited)?.visibleFilters, [self.folder(-2), .allChats])
        XCTAssertEqual(edited.get(Legacy.self)?.futureNative, 37)
        XCTAssertFalse(state.applyVisible([.allChats]))
        XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(state))?.personalFolders)

        var future = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(Legacy(jerkgramFuture: 12))))
        XCTAssertFalse(future.canReplacePersonalFolders)
        XCTAssertFalse(future.applyVisible([self.folder(-2), .allChats]))
        future.filters.append(self.folder(8))
        let saved = try XCTUnwrap(PreferencesEntry(future)?.get(Legacy.self))
        XCTAssertEqual(saved.jerkgramFuture, 12)
        XCTAssertEqual(saved.futureNative, 37)
        XCTAssertEqual(saved.jerkgramLocalFolders, input.jerkgramLocalFolders)
    }

    func testDuplicateOrTruncatedRecordsDoNotAuthorizeReplacement() throws {
        struct Duplicate: Encodable {
            enum Key: CodingKey { case filters, jerkgramLocalFolders }
            func encode(to encoder: Encoder) throws {
                var fields = encoder.container(keyedBy: Key.self)
                try fields.encode([ChatListFilter.allChats], forKey: .filters)
                try fields.encode([WireFolder()], forKey: .jerkgramLocalFolders)
                try fields.encode([WireFolder(id: -3)], forKey: .jerkgramLocalFolders)
            }
        }
        XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(Duplicate())))
        let input = Stored(jerkgramLocalFolders: [WireFolder()], jerkgramVisibleFolderOrder: [0, -2], jerkgramLocalFoldersVersion: nil)
        let bytes = try XCTUnwrap(PreferencesEntry(input)).data
        // The entire PreferencesEntry is replaced. A second root or
        // unrecognized siblings outside the folder dictionary must survive too.
        let sibling = PostboxEncoder()
        sibling.encodeInt32(42, forKey: "future")
        for extra in [bytes, sibling.makeData(), Data([0xff])] {
            XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(data: bytes + extra)))
            XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(data: extra + bytes)))
        }
        for length in [0, 1, 2, 3, 5, 8, 10, bytes.count - 1] {
            let partial = PreferencesEntry(data: Data(bytes.prefix(length)))
            XCTAssertNil(ChatListFiltersState.editable(partial))
        }
        let key = try XCTUnwrap(bytes.range(of: Data("jerkgramLocalFolders".utf8)))
        for size in [Int32.max, -1] as [Int32] {
            var broken = bytes
            let count = key.upperBound + 1
            withUnsafeBytes(of: size) { broken.replaceSubrange(count ..< count + 4, with: $0) }
            XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(data: broken)))
        }
        var nested = bytes
        let duplicate = try XCTUnwrap(nested.range(of: Data("excludePeers".utf8)))
        nested.replaceSubrange(duplicate, with: Data("includePeers".utf8))
        var state = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(data: nested)))
        XCTAssertFalse(state.canReplacePersonalFolders)
        state.filters.append(self.folder(8))
        let saved = try XCTUnwrap(PreferencesEntry(state))
        XCTAssertNotNil(saved.data.range(of: nested[key.lowerBound ..< duplicate.upperBound]))
    }

    func testUnsupportedBlocksSurviveTwoRealPostboxRewrites() throws {
        func rewrite<Value: Codable & Equatable>(_ folders: Value, version: Int32? = nil) throws {
            let original = Stored(jerkgramLocalFolders: folders, jerkgramVisibleFolderOrder: [0, -2, -3], jerkgramLocalFoldersVersion: version)
            var entry = try XCTUnwrap(PreferencesEntry(original))
            for cloudId: Int32 in [5, 6] {
                var state = try XCTUnwrap(ChatListFiltersState.editable(entry))
                XCTAssertNil(state.personalFolders)
                XCTAssertFalse(state.canReplacePersonalFolders)
                XCTAssertEqual(state.filters, state.visibleFilters)
                XCTAssertTrue(state.applyVisible([.allChats, self.folder(cloudId)]))
                state.normalize()
                entry = try XCTUnwrap(PreferencesEntry(state))
                let saved = try XCTUnwrap(entry.get(Stored<Value>.self))
                XCTAssertEqual(saved.filters, [.allChats, self.folder(cloudId)])
                XCTAssertEqual(saved.jerkgramLocalFolders, folders)
                XCTAssertEqual(saved.jerkgramVisibleFolderOrder, original.jerkgramVisibleFolderOrder)
                XCTAssertEqual(saved.jerkgramLocalFoldersVersion, version)
            }
        }
        try rewrite([folder(-2), folder(-3), folder(-2)])
        try rewrite([folder(-2), folder(-3)], version: 2)
        try rewrite(Data("later schema".utf8))
        try rewrite([Int32(1)])
        try rewrite(folder(-2))
        XCTAssertNil(ChatListFiltersState.editable(PreferencesEntry(data: Data())))
        XCTAssertEqual(ChatListFiltersState.editable(nil), .default)
    }

    func testUnsupportedTitleInSingleFolderNeverReachesNativeStickerEncoder() throws {
        struct Pack: Codable, Equatable { let r: Int32 }
        struct Entity: Codable, Equatable {
            var _rawValue: Int32 = 18
            var start: Int32 = 0
            var end: Int32 = 1
            var f: Int64 = 10
            let s: Pack
        }
        struct Title: Codable, Equatable {
            var text = "A"
            let entities: [Entity]
        }
        struct Item: Codable, Equatable {
            let id: Int32
            let titleWithEntities: Title
            var categories: Int32 = 1
            var excludeMuted: Int32 = 0
            var excludeRead: Int32 = 0
            var excludeArchived: Int32 = 0
            var includePeers: [Int64] = [7]
            var pinnedPeers: [Int64] = []
            var excludePeers: [Int64] = []
        }
        for kind: Int32 in [6, 7, 8] {
            let valid = Item(id: -2, titleWithEntities: Title(entities: []))
            let unknown = Item(id: -3, titleWithEntities: Title(entities: [Entity(s: Pack(r: kind))]))
            let original = Stored(jerkgramLocalFolders: [valid, unknown], jerkgramVisibleFolderOrder: [0, -2, -3], jerkgramLocalFoldersVersion: nil)
            var state = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(original)))
            XCTAssertNil(state.personalFolders)
            XCTAssertFalse(state.canReplacePersonalFolders)
            state.filters.append(self.folder(8))
            let stored = try XCTUnwrap(PreferencesEntry(state)?.get(Stored<[Item]>.self))
            XCTAssertEqual(stored.jerkgramLocalFolders, original.jerkgramLocalFolders)
            XCTAssertEqual(stored.filters, state.filters)
        }
    }

    func testCommittedImportReceiptUsesExactRecordOperationAndManifest() throws {
        let operation = UUID()
        let manifest = String(repeating: "a", count: 64)
        let receipt = PersonalImportReceipt(version: 1, recordId: -7, peer: 5, operationId: operation.uuidString, manifestSHA256: manifest,
            keys: ["jerkgram.Messages.SendTextStyle"], settingsDigest: Data(repeating: 1, count: 32), foldersApplied: true, tagRevision: 42)
        let entry = try XCTUnwrap(PreferencesEntry(receipt))
        XCTAssertEqual(PersonalImportReceipt.read(entry, recordId: -7, peer: 5), .committed(receipt))
        XCTAssertEqual(PersonalImportReceipt.read(nil, recordId: -7, peer: 5), .none)
        XCTAssertEqual(PersonalImportReceipt.read(entry, recordId: -6, peer: 5), .unavailable)
        XCTAssertEqual(PersonalImportReceipt.read(entry, recordId: -7, peer: 6), .unavailable)
        XCTAssertEqual(PersonalImportReceipt.read(PreferencesEntry(data: Data()), recordId: -7, peer: 5), .unavailable)
        XCTAssertTrue(receipt.matches(recordId: -7, peer: 5, operation: operation, manifestSHA256: manifest))
        XCTAssertFalse(receipt.matches(recordId: -7, peer: 5, operation: UUID(), manifestSHA256: manifest))
        XCTAssertFalse(receipt.matches(recordId: -7, peer: 5, operation: operation, manifestSHA256: String(repeating: "b", count: 64)))
    }

    // The accumulated test target links SettingsUI. Keep this method in its
    // required registry so missing that dependency cannot yield a green run.
    #if JERKGRAM_PERF_AUDIT && canImport(SettingsUI)
    @MainActor
    func testMixedImportPublishesDefaultsOnlyFromCommittedPostbox() throws {
        typealias Storage = PersonalSettingsTransfer.Storage
        let saved = SavedMessages(owner: PeerId(9))
        let all = saved.ids + [14]
        let tags = try JSONDecoder().decode(PersonalSavedTags.self, from: JSONEncoder().encode(saved.payload(all)))
        let local = ChatListFiltersState.PersonalFolders(folders: [self.folder(-2)], visibleOrder: [0, -2])
        let folders = try JSONDecoder().decode(PersonalFolderTransfer.self, from: JSONEncoder().encode(JSONEncoder().encode(local)))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        let key = "jerkgram.Glass.Enabled"
        let path = "jerkgram.account.9.setting." + key
        defaults.set(false, forKey: path)
        let policy = JerkgramRetentionConfiguration(accountPeerId: 9,
            chatOverrides: [JerkgramChatRetentionOverride(chatPeerId: 71, captureEnabled: false)])
        let policyPath = JerkgramRetentionPreferences.storageKey(9)
        let exceptionPath = "jerkgram.account.9.setting." + JerkgramGhostExceptionsSnapshot.key
        let rules = ["71": [JerkgramGhostFlag.typingActions.rawValue: true, JerkgramGhostFlag.readMessages.rawValue: false]]
        var settings = PersonalSettingsArchive(accountPeerId: 9, toggles: [key: true], stringValues: [:], integerValues: [:])
        settings.ghostExceptions = try XCTUnwrap(JerkgramGhostExceptionsSnapshot(stored: rules))
        var winter = WinterSettings()
        winter.apply(.override(-3, 71, .chime))
        settings.winterV1 = try winter.archiveBytes(record: -3)
        settings.tabOptions = ["hideNews"]
        let archive = try XCTUnwrap(PersonalSettingsArchive.admitted(JSONEncoder().encode(settings), account: 9,
            recordCount: 1, retention: (JSONEncoder().encode(policy), 2)))
        let original = try XCTUnwrap(archive.review(record: 1, defaults: defaults))
        let identity = DocumentImportJournal.Owner(recordId: 1, peerId: 9, isTesting: false)
        func journal() throws -> DocumentImportJournal { try DocumentImportJournal.settings(owner: identity, base: base) }
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "a", count: 64))
        let intent = try journal().beginConfirmed(input, replacing: nil)
        let digest = try XCTUnwrap(original.digest(operation: intent.operationId))
        func store(_ postbox: Postbox) -> PersonalOrganizationStore {
            PersonalOrganizationStore(postbox: postbox, id: AccountRecordId(rawValue: 1), peerId: saved.owner, testingEnvironment: false)
        }
        func attempt(_ postbox: Postbox, refuse: Bool) throws -> PersonalImportReceipt? {
            let client = store(postbox)
            let preview = try XCTUnwrap(self.firstFoundationValue(client.personalOrganizationPreview(folders: folders, tags: tags, allowed: { true })))
            XCTAssertEqual(preview.newLinks, 1)
            if refuse { postbox.failNextPersonalImportForTesting(.commit) }
            return try self.firstFoundationValue(client.restorePersonalOrganization(preview, operation: intent.operationId,
                manifestSHA256: intent.manifestSHA256, keys: original.keys, settingsValues: original.recoveryValues,
                settingsDigest: digest, allowed: { true }))
        }
        try self.withFoundationPostbox({ postbox in
            try self.savedTransaction(postbox) { transaction in
                try saved.seed(transaction)
                _ = transaction.addMessages([saved.message(14)], location: .Random)
            }
            let refused = try attempt(postbox, refuse: true)
            XCTAssertNil(refused)
            let result = Storage.install(refused, for: intent, account: 9, preview: original, suiteName: suite, allowed: { true })
            XCTAssertFalse(result.committed)
            XCTAssertFalse(result.installed)
            XCTAssertFalse(defaults.bool(forKey: path))
            XCTAssertNil(defaults.object(forKey: exceptionPath))
            XCTAssertNil(defaults.object(forKey: policyPath))
            XCTAssertNil(defaults.object(forKey: WinterSettings.key))
            XCTAssertNil(defaults.object(forKey: JerkgramTabs.key(1)))
        }, reopen: [{ postbox in
            XCTAssertEqual(try journal().pending(), intent)
            try self.savedTransaction(postbox) { transaction in try saved.checkExport(transaction, saved.ids) }
            let receipt = try XCTUnwrap(attempt(postbox, refuse: false))
            XCTAssertEqual(receipt.version, 4)
            // Reopen Postbox between its commit and the defaults batch.
            XCTAssertNil(defaults.object(forKey: WinterSettings.key))
        }, { postbox in
            let status = try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true }))
            guard case let .committed(receipt) = status else { return XCTFail("Lost pending import") }
            XCTAssertEqual(try journal().pending(), intent)
            XCTAssertNil(PersonalSettingsArchive.ImportPreview.recovery(receipt, recordId: -3, account: 9, defaults: defaults))
            let recovered = try XCTUnwrap(PersonalSettingsArchive.ImportPreview.recovery(receipt, recordId: 1, account: 9, defaults: defaults))
            XCTAssertEqual(recovered.recoveryValues, original.recoveryValues)
            XCTAssertTrue(Storage.install(receipt, for: intent, account: 9, preview: recovered, suiteName: suite, allowed: { true }).installed)
            XCTAssertFalse(Storage.confirmDefaults(receipt, account: 9, defaults: defaults, synchronize: { false }))
            XCTAssertEqual(try journal().pending(), intent)
        }, { postbox in
            let status = try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true }))
            guard case let .committed(receipt) = status else { return XCTFail("Missing receipt") }
            let reopened = try journal()
            let pending = try XCTUnwrap(reopened.pending())
            XCTAssertEqual(Storage.verify(status, account: 9, pending: pending, defaults: defaults), .matching)
            guard Storage.confirmDefaults(receipt, account: 9, defaults: defaults, synchronize: {
                CFPreferencesSynchronize(suite as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }) else { return XCTFail("Defaults unavailable") }
            try reopened.finishSettings(reopened.advance(pending, to: .storesApplied))
            XCTAssertNil(try journal().pending())
            XCTAssertTrue(UserDefaults(suiteName: suite)?.bool(forKey: path) == true)
            let domain = try XCTUnwrap(UserDefaults(suiteName: suite))
            let restored = PersonalSettingsArchive.capture(9, record: 1, defaults: domain)
            XCTAssertEqual(restored.tabOptions, ["hideNews"])
            XCTAssertNil(domain.object(forKey: JerkgramTabs.key(-3)))
            XCTAssertEqual(WinterSettings.read(from: domain).assignment(account: 1, peer: 71), .chime)
            XCTAssertNil(WinterSettings.read(from: domain).assignment(account: -3, peer: 71))
            XCTAssertEqual(restored.retention, policy)
            XCTAssertEqual(restored.ghostExceptions?.peers, rules)
            try self.savedTransaction(postbox) { transaction in
                try saved.checkExport(transaction, all)
                XCTAssertEqual(ChatListFiltersState.editable(transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters))?.personalFolders, local)
            }
        }])
    }
    #endif

    #if JERKGRAM_PERF_AUDIT
    func testCheckedImportRejectsSQLFailuresWithoutPublishingOrLeavingPartialRows() throws {
        let saved = SavedMessages(owner: PeerId(9))
        let all = saved.ids + [14, 15]
        let payload = try saved.payload(all)
        let tags = try JSONDecoder().decode(PersonalSavedTags.self, from: JSONEncoder().encode(payload))
        let local = ChatListFiltersState.PersonalFolders(folders: [self.folder(-2)], visibleOrder: [0, -2])
        let folders = try JSONDecoder().decode(PersonalFolderTransfer.self, from: JSONEncoder().encode(JSONEncoder().encode(local)))
        let operation = UUID()
        let manifest = String(repeating: "a", count: 64)
        let receiptKey = ValueBoxKey(length: 4)
        receiptKey.setInt32(0, value: 0x4a470006)
        let revision = ValueBoxKey(length: 4)
        revision.setInt32(0, value: 0x4a470003)
        var previousRevision: PreferencesEntry?
        func store(_ postbox: Postbox) -> PersonalOrganizationStore {
            return PersonalOrganizationStore(postbox: postbox, id: AccountRecordId(rawValue: 1), peerId: saved.owner, testingEnvironment: false)
        }
        func attempt(_ postbox: Postbox, fault: PersonalImportFault?) throws -> PersonalImportReceipt? {
            let client = store(postbox)
            let preview = try XCTUnwrap(self.firstFoundationValue(client.personalOrganizationPreview(folders: folders, tags: tags, allowed: { true })))
            XCTAssertEqual(preview.newLinks, 2)
            if let fault { postbox.failNextPersonalImportForTesting(fault) }
            return try self.firstFoundationValue(client.restorePersonalOrganization(preview, operation: operation, manifestSHA256: manifest,
                keys: ["jerkgram.Glass.Enabled"], settingsValues: ["1"], settingsDigest: Data(repeating: 7, count: 32), allowed: { true }))
        }
        func unchanged(_ postbox: Postbox) throws {
            XCTAssertEqual(try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true })), .none)
            try self.savedTransaction(postbox) { transaction in
                try saved.checkExport(transaction, saved.ids)
                XCTAssertNil(transaction.getPreferencesEntry(key: receiptKey))
                XCTAssertNil(transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters))
                XCTAssertEqual(transaction.getPreferencesEntry(key: revision), previousRevision)
            }
        }
        try self.withFoundationPostbox({ postbox in
            try self.savedTransaction(postbox) { transaction in
                try saved.seed(transaction)
                _ = transaction.addMessages([saved.message(14), saved.message(15)], location: .Random)
                previousRevision = try XCTUnwrap(transaction.getPreferencesEntry(key: revision))
            }
            try unchanged(postbox)
            let events = Atomic(value: 0)
            let view = postbox.preferencesView(keys: [receiptKey, PreferencesKeys.chatListFilters])
                .start(next: { _ in _ = events.modify { $0 + 1 } })
            defer { view.dispose() }
            let faults: [PersonalImportFault] = [.begin, .tag(1, rollback: false), .tag(5, rollback: true),
                .preference(revision), .preference(PreferencesKeys.chatListFilters), .preference(receiptKey), .commit]
            for fault in faults {
                XCTAssertNil(try attempt(postbox, fault: fault))
                try unchanged(postbox)
                XCTAssertEqual(events.with { $0 }, 1)
            }
        }, reopen: [{ postbox in
            try unchanged(postbox)
            let receipt = try XCTUnwrap(attempt(postbox, fault: nil))
            XCTAssertTrue(receipt.confirmsOrganization)
            XCTAssertTrue(receipt.matches(recordId: 1, peer: 9, operation: operation, manifestSHA256: manifest))
            XCTAssertEqual(try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true })), .committed(receipt))
        }, { postbox in
            let status = try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true }))
            guard case let .committed(receipt) = status else { return XCTFail("Missing durable receipt") }
            XCTAssertEqual(receipt.operationId, operation.uuidString)
            let wrong = PersonalOrganizationStore(postbox: postbox, id: AccountRecordId(rawValue: 2), peerId: saved.owner, testingEnvironment: false)
            XCTAssertEqual(try self.firstFoundationValue(wrong.personalImportStatus(allowed: { true })), .unavailable)
            try self.savedTransaction(postbox) { transaction in
                try saved.checkExport(transaction, all)
                XCTAssertNotEqual(transaction.getPreferencesEntry(key: revision), previousRevision)
                let state = try XCTUnwrap(ChatListFiltersState.editable(transaction.getPreferencesEntry(key: PreferencesKeys.chatListFilters)))
                XCTAssertEqual(state.personalFolders, local)
            }
        }])
    }
    #endif

    func testAppearanceArchiveConfirmsExactPostboxVersionAndSurvivesReopen() throws {
        typealias Store = JerkgramLocalAppearanceStore
        let saved = SavedMessages(owner: PeerId(9))
        let manifest = String(repeating: "5", count: 64)
        var style = JerkgramLocalAppearanceSettings(owner: -7, peer: 9, testing: false)
        style.colorsEnabled = true
        style.profileColor = 3
        style.revision = 15
        let archive = JerkgramLocalAppearanceBackup(settings: style)
        func store(_ postbox: Postbox) -> PersonalOrganizationStore {
            PersonalOrganizationStore(postbox: postbox, id: AccountRecordId(rawValue: 1), peerId: saved.owner, testingEnvironment: false)
        }
        func preview(_ postbox: Postbox, _ incoming: JerkgramLocalAppearanceBackup?) throws -> PersonalOrganizationPreview {
            try XCTUnwrap(self.firstFoundationValue(store(postbox).personalOrganizationPreview(
                folders: nil, tags: nil, appearance: incoming, allowed: { true })))
        }
        func restore(_ postbox: Postbox, _ approval: PersonalOrganizationPreview) throws -> PersonalImportReceipt? {
            try self.firstFoundationValue(store(postbox).restorePersonalOrganization(approval, operation: UUID(),
                manifestSHA256: manifest, keys: [], settingsValues: [], settingsDigest: Data(repeating: 1, count: 32), allowed: { true }))
        }
        try self.withFoundationPostbox({ postbox in
            try self.savedTransaction(postbox) { transaction in try saved.seed(transaction) }
            let export = try preview(postbox, nil)
            XCTAssertNil(export.appearanceForExport)
            let all = try XCTUnwrap(self.firstFoundationValue(store(postbox).confirmPersonalExport(export, allowed: { true })))
            XCTAssertNil(all.appearance)
            XCTAssertEqual(all.tags.owner, saved.owner.toInt64())
            XCTAssertEqual(all.tags.count, 1)
            XCTAssertEqual(all.tags.links, saved.ids.count)
            XCTAssertEqual(all.folders.count, 0)
            XCTAssertNil(try self.firstFoundationValue(store(postbox).confirmPersonalExport(export, allowed: { false })))
            XCTAssertNil(try restore(postbox, export))
            let stale = try preview(postbox, archive)
            var other = JerkgramLocalAppearanceSettings(owner: 1, peer: 9, testing: false)
            other.revision = 4
            other.emojiEnabled = true
            let previous = try XCTUnwrap(PreferencesEntry(other))
            try self.savedTransaction(postbox) { $0.setPreferencesEntry(key: Store.legacyKey, value: previous) }
            XCTAssertNil(try restore(postbox, stale))
            let check = try self.firstFoundationValue(store(postbox).confirmPersonalExport(export, allowed: { true }))
            XCTAssertNil(check)
            XCTAssertEqual(try preview(postbox, nil).appearanceForExport, JerkgramLocalAppearanceBackup(settings: other))
            let approved = try preview(postbox, archive)
            #if JERKGRAM_PERF_AUDIT
            postbox.failNextPersonalImportForTesting(.commit)
            XCTAssertNil(try restore(postbox, approved))
            XCTAssertEqual(try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true })), .none)
            try self.savedTransaction(postbox) { transaction in
                XCTAssertNil(transaction.getPreferencesEntry(key: Store.key))
                XCTAssertEqual(transaction.getPreferencesEntry(key: Store.legacyKey), previous)
            }
            #endif
            let receipt = try XCTUnwrap(restore(postbox, approved))
            XCTAssertEqual(receipt.version, 5)
            XCTAssertEqual(receipt.appearanceRevision, 5)
            XCTAssertTrue(receipt.keys.isEmpty)
            XCTAssertEqual(try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true })), .committed(receipt))
            XCTAssertNil(try restore(postbox, approved))
        }, reopen: [{ postbox in
            XCTAssertEqual(try preview(postbox, nil).appearanceForExport, archive)
            let repeated = try XCTUnwrap(restore(postbox, preview(postbox, archive)))
            XCTAssertEqual(repeated.appearanceRevision, 5)
            try self.savedTransaction(postbox) { transaction in
                let current = try XCTUnwrap(transaction.getPreferencesEntry(key: Store.key))
                let value = try XCTUnwrap(Store.decode(current, owner: 1, peer: 9, testing: false))
                XCTAssertEqual(value.profileColor, 3)
                XCTAssertEqual(transaction.getPreferencesEntry(key: Store.legacyKey)?.get(JerkgramLocalAppearanceSettings.self)?.revision, 4)
                let unknown = try XCTUnwrap(PreferencesEntry(UnknownAppearanceFixture(laterSchema: 7)))
                transaction.setPreferencesEntry(key: Store.key, value: unknown)
            }
            XCTAssertEqual(try self.firstFoundationValue(store(postbox).personalImportStatus(allowed: { true })), .unavailable)
            XCTAssertNil(try self.firstFoundationValue(store(postbox).personalOrganizationPreview(
                folders: nil, tags: nil, appearance: archive, allowed: { true })))
        }])
    }

    func testBuild203AppearanceAndFoundationReceiptHaveIndependentSlots() throws {
        typealias Store = JerkgramLocalAppearanceStore
        var style = JerkgramLocalAppearanceSettings(owner: -7, peer: 5, testing: false)
        style.colorsEnabled = true
        style.profileColor = 3
        let legacy = try XCTUnwrap(PreferencesEntry(style))
        let receipt = PersonalImportReceipt(version: 3, recordId: -7, peer: 5, operationId: UUID().uuidString,
            manifestSHA256: String(repeating: "a", count: 64), keys: [], settingsDigest: Data(repeating: 1, count: 32),
            foldersApplied: true, tagRevision: nil, settingsValues: [])
        let previous = try XCTUnwrap(PreferencesEntry(receipt))
        func key(_ old: PreferencesEntry?, _ latest: PreferencesEntry?) -> ValueBoxKey? {
            PersonalImportReceipt.key(legacy: old, current: latest, recordId: -7, peer: 5, testing: false)
        }
        XCTAssertEqual(key(legacy, nil), Store.receiptKey)
        XCTAssertEqual(key(legacy, previous), Store.receiptKey)
        XCTAssertEqual(key(previous, nil), Store.legacyKey)
        XCTAssertNil(key(previous, previous))
        XCTAssertNil(key(try XCTUnwrap(PreferencesEntry(UnknownAppearanceFixture(laterSchema: 7))), nil))
        XCTAssertNil(Store.read(current: previous, legacy: legacy, owner: -7, peer: 5, testing: false))
        XCTAssertNil(Store.read(current: nil, legacy: legacy, owner: -7, peer: 5, testing: true))
        try self.withFoundationPostbox({ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                transaction.setPreferencesEntry(key: Store.legacyKey, value: legacy)
            })
            try self.firstFoundationValue(box.personalImport(allowed: { true }) { transaction -> Bool? in
                let exact = transaction.getPreferencesEntry(key: Store.legacyKey)
                guard let destination = key(exact, nil), destination == Store.receiptKey else { return nil }
                transaction.setPreferencesEntry(key: destination, value: previous)
                return true
            })
        }, reopen: [{ box in
            try self.firstFoundationValue(box.transaction { transaction -> Void in
                let exact = transaction.getPreferencesEntry(key: Store.legacyKey)
                XCTAssertEqual(exact, legacy)
                XCTAssertEqual(Store.read(current: nil, legacy: exact, owner: -7, peer: 5, testing: false), style)
                let stored = transaction.getPreferencesEntry(key: Store.receiptKey)
                XCTAssertEqual(PersonalImportReceipt.read(stored, recordId: -7, peer: 5), .committed(receipt))
            })
        }])
    }

    func testRecoveryReceiptVersionsAndTargetShape() throws {
        let operation = UUID()
        func record(_ version: Int32, _ values: [String]?, keys: [String] = ["jerkgram.Glass.Enabled"]) -> PersonalImportReceipt {
            return PersonalImportReceipt(version: version, recordId: -7, peer: 5, operationId: operation.uuidString,
                manifestSHA256: String(repeating: "a", count: 64), keys: keys, settingsDigest: Data(repeating: 1, count: 32),
                foldersApplied: true, tagRevision: nil, settingsValues: values)
        }
        for item in [record(1, nil), record(2, ["0"]), record(2, [], keys: []), record(3, ["0"])] {
            let raw = try XCTUnwrap(PreferencesEntry(item))
            XCTAssertEqual(PersonalImportReceipt.read(raw, recordId: -7, peer: 5), .committed(item))
            XCTAssertEqual(PersonalImportReceipt.read(raw, recordId: 7, peer: 5), .unavailable)
        }
        for item in [record(1, ["0"]), record(2, nil), record(2, []), record(2, [""]), record(4, ["0"]),
                     record(2, ["1", "0"], keys: ["jerkgram.Glass.Enabled", "jerkgram.Glass.Enabled"])] {
            let raw = try XCTUnwrap(PreferencesEntry(item))
            XCTAssertEqual(PersonalImportReceipt.read(raw, recordId: -7, peer: 5), .unavailable)
        }
    }

    func testNativeRewritePreservesPrivateRecordsWithoutUploadingThem() throws {
        struct Legacy: Codable {
            let filters: [ChatListFilter]
            let jerkgramLocalFolders: [ChatListFilter]
            let jerkgramVisibleFolderOrder: [Int32]
        }
        let original = Legacy(filters: [.allChats, folder(3), folder(4)], jerkgramLocalFolders: [folder(-2), folder(-3), folder(-4)], jerkgramVisibleFolderOrder: [0, -2, 3, -3, 4, -4])
        var state = try JSONDecoder().decode(ChatListFiltersState.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(state.filters, original.filters)
        state.filters = [.allChats, folder(5), folder(4)]
        let saved = try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(saved.filters, state.filters)
        XCTAssertEqual(saved.jerkgramLocalFolders, original.jerkgramLocalFolders)
        XCTAssertEqual(saved.jerkgramVisibleFolderOrder, original.jerkgramVisibleFolderOrder)
        XCTAssertEqual(state.personalFolders?.rebased(on: state.filters), [0, 5, -2, -3, 4, -4])
        XCTAssertNil(ChatListFiltersState.default.personalFolders)
    }

    func testPartialAndRepeatedLegacyOrderKeepsEveryPersonalFolder() throws {
        let local = [folder(-2), folder(-3), folder(-4)]
        let restored = try XCTUnwrap(ChatListFiltersState.PersonalFolders.restoring(local, order: [0, -2, 7, -2, -99, 8]))
        XCTAssertEqual(restored.rebased(on: [.allChats, folder(7), folder(8)]), [0, 7, -2, 8, -3, -4])
        let unordered = try XCTUnwrap(ChatListFiltersState.PersonalFolders.restoring(local, order: []))
        XCTAssertEqual(unordered.rebased(on: [.allChats]), [0, -2, -3, -4])
        XCTAssertNil(ChatListFiltersState.PersonalFolders.restoring([folder(-2), folder(-2)], order: []))
    }

    func testLocalCreationNeedsAFullCloudAndAnEditableRecord() throws {
        var state = ChatListFiltersState.default
        let cloud: [ChatListFilter] = [.allChats, folder(3), folder(4)]
        state.filters = cloud
        guard case let .filter(_, title, _, data) = folder(-2) else { return XCTFail() }
        XCTAssertNil(state.appendPersonalFolder(title: title, data: data, limit: 3))
        var shared = data
        shared.isShared = true
        XCTAssertNil(state.appendPersonalFolder(title: title, data: shared, limit: 2))
        XCTAssertEqual(state.visibleFilters, cloud)
        let first = try XCTUnwrap(state.appendPersonalFolder(title: title, data: data, limit: 2))
        let second = try XCTUnwrap(state.appendPersonalFolder(title: title, data: data, limit: 2))
        XCTAssertLessThan(first.id, -1)
        XCTAssertLessThan(second.id, -1)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(state.filters, cloud)
        XCTAssertTrue(state.hasCloudFolderSlot(limit: 3))
        let stored = try XCTUnwrap(PreferencesEntry(state))
        let restored = try XCTUnwrap(ChatListFiltersState.editable(stored))
        XCTAssertEqual(restored.visibleFilters, cloud + [first, second])
        XCTAssertEqual(restored.filters, cloud)
        let unknown = Stored(filters: cloud, jerkgramLocalFolders: [WireFolder()],
            jerkgramVisibleFolderOrder: [0, -2, 3, 4], jerkgramLocalFoldersVersion: 999)
        var blocked = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(unknown)))
        XCTAssertFalse(blocked.canReplacePersonalFolders)
        XCTAssertNil(blocked.appendPersonalFolder(title: title, data: data, limit: 2))
        XCTAssertEqual(blocked.filters, cloud)
        state.filters = (2 ... 254).map { folder(Int32($0)) }
        XCTAssertFalse(state.hasCloudFolderSlot(limit: 999))
    }

    func testPersonalTabsPreserveUnreadTuplesAndOnlyLockExcessCloudRows() {
        let rows: [(ChatListFilter, Int, Bool)] = [(.allChats, 0, false), (folder(-2), 1, false),
            (folder(2), 9, true), (folder(3), 3, false), (folder(-3), 6, true), (folder(4), 7, true)]
        let (items, limit) = personalFolderTabs(rows, cloudLimit: 1)
        XCTAssertEqual(limit, 3)
        XCTAssertEqual(items.map { $0.0.id }, [0, -2, 2, -3, 3, 4])
        XCTAssertEqual(items.map { $0.1 }, [0, 1, 9, 6, 3, 7])
        XCTAssertEqual(items.map { $0.2 }, [false, false, true, true, false, true])
        XCTAssertEqual(personalFolderTabs(rows, cloudLimit: 0).0.map { $0.0.id }, [0, -2, -3, 2, 3, 4])
        for value in [Int32(3), nil] {
            let (all, unlocked) = personalFolderTabs(rows, cloudLimit: value)
            XCTAssertEqual(all.map { $0.0 }, rows.map { $0.0 })
            XCTAssertNil(unlocked)
        }
        XCTAssertEqual(personalFolderTabs(rows.filter { !$0.0.isPersonalFolder }, cloudLimit: 1).1, 1)
    }

    func testFolderColorsIncludeLocalRowsOnceWithoutUploadingThem() throws {
        struct Legacy: Encodable {
            let filters: [ChatListFilter]
            let jerkgramLocalFolders: [ChatListFilter]
            let jerkgramVisibleFolderOrder: [Int32]
        }
        let legacy = Legacy(filters: [.allChats, folder(7)], jerkgramLocalFolders: [folder(-2)], jerkgramVisibleFolderOrder: [])
        var state = try JSONDecoder().decode(ChatListFiltersState.self, from: JSONEncoder().encode(legacy))
        var calls = 0
        for _ in 0 ..< 2 {
            state.assignMissingFolderColors {
                calls += 1
                return PeerNameColor(rawValue: 1)
            }
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(state.filters.map(\.id), [0, 7])
        XCTAssertEqual(state.visibleFilters.map(\.id), [0, 7, -2])
        XCTAssertEqual(try JSONDecoder().decode(ChatListFiltersState.self, from: JSONEncoder().encode(state)).visibleFilters, state.visibleFilters)
    }

    func testRejectsSharedDuplicateAndNativeRecords() {
        typealias Local = ChatListFiltersState.PersonalFolders
        XCTAssertFalse(Local(folders: [folder(-2, shared: true)], visibleOrder: [-2]).valid)
        XCTAssertFalse(Local(folders: [folder(-2), folder(-2)], visibleOrder: [-2]).valid)
        XCTAssertFalse(Local(folders: [folder(-2)], visibleOrder: [-2, -2]).valid)
        XCTAssertFalse(Local(folders: [folder(2)], visibleOrder: [2]).valid)
    }

    func testVisibleEditsNeverSchedulePersonalIdsForSync() throws {
        let wire = ChatListFiltersState.PersonalFolders(folders: [folder(-2)], visibleOrder: [0, -2, 3])
        struct Legacy: Encodable {
            let filters: [ChatListFilter]
            let jerkgramLocalFolders: [ChatListFilter]
            let jerkgramVisibleFolderOrder: [Int32]
        }
        let original = Legacy(filters: [.allChats, folder(3)], jerkgramLocalFolders: wire.folders, jerkgramVisibleFolderOrder: wire.visibleOrder)
        var state = try JSONDecoder().decode(ChatListFiltersState.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(state.visibleFilters.map(\.id), [0, -2, 3])
        guard case let .filter(_, _, _, data) = folder(-2) else { return XCTFail() }
        let renamed = ChatListFilter.filter(id: -2, title: ChatFolderTitle(text: "Edited", entities: [], enableAnimations: true), emoticon: nil, data: data)
        XCTAssertFalse(state.applyVisible([.allChats, folder(3), renamed]))
        XCTAssertEqual(state.visibleFilters, [.allChats, folder(3), renamed])
        XCTAssertEqual(state.filters, original.filters)
        XCTAssertFalse(state.applyVisible([.allChats, folder(-2, shared: true)]))
        XCTAssertFalse(state.applyVisible([.allChats, folder(-3)]))
        XCTAssertEqual(state.visibleFilters.last, renamed)
        XCTAssertTrue(state.applyVisible([.allChats, renamed, folder(4)]))
        XCTAssertEqual(state.filters.map(\.id), [0, 4])
        XCTAssertFalse(state.applyVisible(state.filters))
        XCTAssertNil(state.personalFolders)
        XCTAssertFalse(state.applyVisible([.allChats, renamed]))
        XCTAssertEqual(state.visibleFilters.map(\.id), [0, 4])
    }

    func testEditorCannotWriteAnUnreadableTitle() throws {
        let local = self.folder(-2)
        let input = Stored(jerkgramLocalFolders: [local], jerkgramVisibleFolderOrder: [0, -2], jerkgramLocalFoldersVersion: nil)
        var state = try XCTUnwrap(ChatListFiltersState.editable(PreferencesEntry(input)))
        guard case let .filter(_, _, _, data) = local else { return XCTFail() }
        for kind: MessageTextEntityType in [.Unknown, .CustomEmoji(stickerPack: .tonGifts, fileId: 1),
                                            .CustomEmoji(stickerPack: .iconChannelStatusEmoji, fileId: 2)] {
            let title = ChatFolderTitle(text: "A", entities: [.init(range: 0 ..< 1, type: kind)], enableAnimations: true)
            XCTAssertFalse(state.applyVisible([.allChats, .filter(id: -2, title: title, emoticon: nil, data: data)]))
            XCTAssertEqual(state.visibleFilters, [.allChats, local])
        }
    }

    func testPortableInputRejectsUnknownNestedData() throws {
        struct Wire: Encodable {
            var folders: [WireFolder]
            var visibleOrder: [Int32] = [0, -2]
            var future: Int32?
        }
        func decode(_ source: Wire) throws -> PersonalFolderTransfer {
            let bytes = try JSONEncoder().encode(source)
            return try JSONDecoder().decode(PersonalFolderTransfer.self, from: JSONEncoder().encode(bytes))
        }
        XCTAssertEqual(try decode(Wire(folders: [WireFolder()])).count, 1)
        let punctuated = WireFolder(titleWithEntities: WireTitle(text: "A:\\\"B"))
        XCTAssertEqual(try decode(Wire(folders: [punctuated])).count, 1)
        let json = String(decoding: try JSONEncoder().encode(Wire(folders: [WireFolder()])), as: UTF8.self)
        for key in ["excludeMuted", #"excludeM\u0075ted"#] {
            let duplicate = json.replacingOccurrences(of: #""excludeMuted":0"#, with: #""excludeMuted":0,"\#(key)":2"#)
            XCTAssertNotEqual(json, duplicate)
            let field = try JSONEncoder().encode(Data(duplicate.utf8))
            XCTAssertThrowsError(try JSONDecoder().decode(PersonalFolderTransfer.self, from: field))
        }
        XCTAssertThrowsError(try decode(Wire(folders: [WireFolder()], future: 1)))
        XCTAssertThrowsError(try decode(Wire(folders: [WireFolder(future: 9)])))
        XCTAssertThrowsError(try decode(Wire(folders: [WireFolder(titleWithEntities: WireTitle(future: 9))])))
        for entity in [WireEntity(_rawValue: 99), WireEntity(_rawValue: 10), WireEntity(_rawValue: nil),
                       WireEntity(future: 1), WireEntity(_rawValue: 18, s: WirePack(future: 8), f: 1)] {
            let item = WireFolder(titleWithEntities: WireTitle(entities: [entity]))
            XCTAssertThrowsError(try decode(Wire(folders: [item])))
        }
    }

    func testPortableFoldersAcceptLegacyBytesRejectLocalPeersAndMalformedInput() throws {
        typealias Local = ChatListFiltersState.PersonalFolders
        func decode(_ value: Local) throws -> PersonalFolderTransfer {
            let legacyBytes = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(PersonalFolderTransfer.self, from: JSONEncoder().encode(legacyBytes))
        }
        let local = Local(folders: [folder(-2)], visibleOrder: [0, -2, 3])
        let admitted = try decode(local)
        XCTAssertEqual(admitted.count, 1)
        let encoded = try JSONEncoder().encode(admitted)
        let bytes = try JSONDecoder().decode(Data.self, from: encoded)
        XCTAssertEqual(try JSONDecoder().decode(Local.self, from: bytes), local)
        XCTAssertThrowsError(try decode(Local(folders: [folder(-2, shared: true)], visibleOrder: [-2])))
        XCTAssertThrowsError(try decode(Local(folders: [folder(-2)], visibleOrder: [-3, -2])))
        XCTAssertThrowsError(try decode(Local(folders: [folder(-2)], visibleOrder: [-1, -2])))
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var records = try XCTUnwrap(wire["folders"] as? [[String: Any]])
        let original = records[0]
        func decodeWith(_ key: String, _ replacement: Any) throws -> PersonalFolderTransfer {
            records[0] = original
            records[0][key] = replacement
            wire["folders"] = records
            let modified = try JSONSerialization.data(withJSONObject: wire)
            return try JSONDecoder().decode(PersonalFolderTransfer.self, from: JSONEncoder().encode(modified))
        }
        for id: Int64 in [0, -1, Int64.max, (3 << 32) + 77] {
            XCTAssertThrowsError(try decodeWith("includePeers", [id]))
        }
        for key in ["t", "excludeMuted", "excludeArchived", "excludeRead"] {
            XCTAssertThrowsError(try decodeWith(key, 2))
        }
        var title = try XCTUnwrap(original["titleWithEntities"] as? [String: Any])
        title["entities"] = [["_rawValue": 11, "start": 0, "end": 1]]
        XCTAssertThrowsError(try decodeWith("titleWithEntities", title))
        for kind in [5, 6, 7, 8] {
            let entity: [String: Any] = ["_rawValue": 18, "start": 0, "end": 1, "f": 10, "s": ["r": kind]]
            title["entities"] = [entity]
            if kind == 5 {
                let accepted = try decodeWith("titleWithEntities", title)
                XCTAssertNoThrow(try JSONEncoder().encode(accepted))
            } else {
                XCTAssertThrowsError(try decodeWith("titleWithEntities", title))
            }
        }
    }
}

private let foundationPostboxLogging: Void = {
    let path = NSTemporaryDirectory() + "foundation-postbox-log-\(getpid())"
    let logger = Logger(rootPath: path, basePath: path)
    logger.logToFile = false
    logger.logToConsole = false
    Logger.setSharedLogger(logger)
}()

extension XCTestCase {
    func initializeFoundationAccountTests() {
        _ = foundationPostboxLogging
        initializeAccountManagement()
    }

    func firstFoundationValue<T>(_ signal: Signal<T, NoError>, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let completed = self.expectation(description: "Postbox result")
        let result = Atomic<T?>(value: nil)
        let token = (signal |> take(1)).start(next: { _ = result.swap($0) }, completed: { completed.fulfill() })
        defer { token.dispose() }
        self.wait(for: [completed], timeout: 30)
        return try XCTUnwrap(result.with { $0 }, file: file, line: line)
    }

    func withFoundationPostbox(_ body: (Postbox) throws -> Void, reopen: [(Postbox) throws -> Void] = []) throws {
        try self.withFoundationPostboxAndWriter({ primary, _ in try body(primary) }, reopen: reopen)
    }

    func withFoundationPostboxAndWriter(_ body: (Postbox, () throws -> Postbox) throws -> Void,
                                        reopen: [(Postbox) throws -> Void] = []) throws {
        // Match application startup even when this test runs first in an isolated bundle.
        self.initializeFoundationAccountTests()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("personal-organization-" + UUID().uuidString)
        let encryption = ValueBoxEncryptionParameters(forceEncryptionIfNoSet: false, key: try XCTUnwrap(.init(data: Data(count: 32))),
                                                       salt: try XCTUnwrap(.init(data: Data(count: 16))))
        func open(main: Bool = true) throws -> Postbox {
            let opened = try self.firstFoundationValue(openPostbox(basePath: directory.path, seedConfiguration: telegramPostboxSeedConfiguration,
                encryptionParameters: encryption, timestampForAbsoluteTimeBasedOperations: Int32(Date().timeIntervalSince1970),
                isMainProcess: main, isTemporary: false, isReadOnly: false, useCopy: false, useCaches: true, removeDatabaseOnError: false)
                |> filter { result in
                    if case .upgrading = result { return false }
                    return true
                })
            guard case let .postbox(postbox) = opened else { throw CocoaError(.fileReadUnknown) }
            return postbox
        }
        defer {
            Postbox.sharedQueue.sync {}
            try? FileManager.default.removeItem(at: directory)
        }
        weak var previous: Postbox?
        func session(_ run: (Postbox) throws -> Void) throws {
            let postbox = try open()
            previous = postbox
            defer {
                _ = try? self.firstFoundationValue(postbox.transaction { _ in })
                _ = try? self.firstFoundationValue(postbox.mediaBox.storageBox.all())
                _ = try? self.firstFoundationValue(postbox.mediaBox.cacheStorageBox.all())
                postbox.mediaBox.dataQueue.sync {}
            }
            try run(postbox)
        }
        try session { primary in
            var secondary: Postbox?
            defer {
                if let writer = secondary {
                    _ = try? self.firstFoundationValue(writer.transaction { _ in })
                    _ = try? self.firstFoundationValue(writer.mediaBox.storageBox.all())
                    _ = try? self.firstFoundationValue(writer.mediaBox.cacheStorageBox.all())
                    writer.mediaBox.dataQueue.sync {}
                }
            }
            try body(primary, {
                if let secondary { return secondary }
                let writer = try open(main: false)
                secondary = writer
                return writer
            })
        }
        for next in reopen {
            // PostboxImpl closes its ValueBox on sharedQueue. Never run a
            // restart assertion on a second handle while the first is alive.
            Postbox.sharedQueue.sync {}
            guard previous == nil else { throw CocoaError(.fileReadUnknown) }
            try session(next)
        }
    }
}
