import Foundation
import CoreFoundation
import CryptoKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import XCTest
@testable import SettingsUI

final class PersonalSettingsArchiveTests: XCTestCase {
    private let master = "jerkgram.Glass.Enabled"
    private let child = "jerkgram.ProfileBlur.Animated"
    private let style = "jerkgram.Messages.SendTextStyle"

    @MainActor
    func testWinterAndTabsCrossTheActualDefaultsBatchOnlyForReviewedAccount() throws {
        let suite = "org.jerkgram.personalization." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        var state = WinterSettings()
        state.apply(.override(5, 23, .frost))
        state.apply(.override(9, 23, .pole))
        store.set(try JSONEncoder().encode(state), forKey: WinterSettings.key)
        store.set(["hideNews"], forKey: JerkgramTabs.key(5))
        var source = WinterSettings()
        source.apply(.mode(.combined))
        source.apply(.override(2, 23, .chime))
        source.apply(.override(9, 23, .frost))
        var payload = PersonalSettingsArchive(accountPeerId: 7, toggles: [:], stringValues: [:], integerValues: [:])
        payload.winterV1 = try source.archiveBytes(record: 2)
        payload.tabOptions = ["hideCalls"]
        let data = try payload.encoded().data
        let restored = try XCTUnwrap(PersonalSettingsArchive.admitted(data, account: 7, recordCount: 0))
        XCTAssertNil(restored.review(defaults: store))
        let preview = try XCTUnwrap(restored.review(record: 5, defaults: store))
        let operation = UUID()
        let digest = try XCTUnwrap(preview.digest(operation: operation))
        XCTAssertFalse(preview.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        let after = WinterSettings.read(from: reopened)
        XCTAssertEqual(after.assignment(account: 5, peer: 23), .chime)
        XCTAssertEqual(after.assignment(account: 9, peer: 23), .pole)
        XCTAssertNil(after.assignment(account: 2, peer: 23))
        XCTAssertEqual(reopened.stringArray(forKey: JerkgramTabs.key(5)), ["hideCalls"])
        XCTAssertNil(reopened.object(forKey: JerkgramTabs.key(2)))
        XCTAssertTrue(PersonalSettingsArchive.ImportPreview.verified(account: 7, record: 5, operation: operation, keys: preview.keys, digest: digest, defaults: reopened))
        XCTAssertFalse(PersonalSettingsArchive.ImportPreview.verified(account: 7, record: 9, operation: operation, keys: preview.keys, digest: digest, defaults: reopened))
        let replay = try XCTUnwrap(restored.review(record: 5, defaults: reopened))
        XCTAssertTrue(replay.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        reopened.set(Data([0xff]), forKey: WinterSettings.key)
        XCTAssertNil(restored.review(record: 5, defaults: reopened))
        XCTAssertFalse(replay.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(reopened.data(forKey: WinterSettings.key), Data([0xff]))
    }

    @MainActor
    func testCompatibilityFieldsRemainTypedAcrossConfirmedBatchAndReopen() throws {
        let suite = "org.jerkgram.transfer." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prefix = "jerkgram.account.7.setting."
        let days = "jerkgram.Messages.DeletedMediaRetentionDays"
        let bytes = "jerkgram.Messages.DeletedMediaCacheLimit"
        let base = "jerkgram.Stars.LocalBalance.BaseAmount"
        let integers: [String: Int64] = [days: -1, bytes: 5_368_709_120]
        let payload = PersonalSettingsArchive(accountPeerId: 7, toggles: [:], stringValues: [base: "0.25"], integerValues: integers)
        let copy = try payload.encoded()
        XCTAssertNil(PersonalSettingsArchive.admitted(copy.data, account: 7, recordCount: 1))
        let input = try XCTUnwrap(PersonalSettingsArchive.admitted(copy.data, account: 7, recordCount: 3))
        XCTAssertEqual(input, payload)
        store.set(true, forKey: prefix + days)
        XCTAssertNil(input.review(defaults: store))
        XCTAssertThrowsError(try PersonalSettingsArchive.capture(7, defaults: store).encoded())
        store.removeObject(forKey: prefix + days)
        let preview = try XCTUnwrap(input.review(defaults: store))
        XCTAssertFalse(preview.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertFalse(preview.install(committed: true, account: 8, suiteName: suite, allowed: { true }))
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        let saved = PersonalSettingsArchive.capture(7, defaults: reopened)
        XCTAssertEqual(saved, payload)
        XCTAssertNil(saved.retention)
        XCTAssertNil(reopened.object(forKey: "jerkgram.account.8.setting." + bytes))
        let operation = UUID()
        let digest = try XCTUnwrap(preview.digest(operation: operation))
        XCTAssertTrue(PersonalSettingsArchive.ImportPreview.verified(account: 7, operation: operation, keys: preview.keys, digest: digest, defaults: reopened))
        reopened.set(true, forKey: prefix + days)
        XCTAssertFalse(PersonalSettingsArchive.ImportPreview.verified(account: 7, operation: operation, keys: preview.keys, digest: digest, defaults: reopened))
    }

    @MainActor
    func testGhostExceptionsCrossTheActualDefaultsBatchAsOneSetting() throws {
        let suite = "org.jerkgram.transfer." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let key = "jerkgram.account.7.setting.jerkgram.GhostMode.Exceptions"
        let other = "jerkgram.account.8.setting.jerkgram.GhostMode.Exceptions"
        let peer = ["5": ["jerkgram.GhostMode.ReadMessages": true, "jerkgram.GhostMode.TypingActions": false]]
        let prior = ["3": ["jerkgram.GhostMode.ReadMessages": false]]
        store.set(peer, forKey: key)
        store.set(prior, forKey: other)
        let snapshot = PersonalSettingsArchive.capture(7, defaults: store)
        XCTAssertEqual(snapshot.count, 1)
        let copy = try snapshot.encoded()
        let input = try XCTUnwrap(PersonalSettingsArchive.admitted(copy.data, account: 7, recordCount: 0))
        store.set(prior, forKey: key)
        let preview = try XCTUnwrap(input.review(defaults: store))
        XCTAssertFalse(preview.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertFalse(preview.install(committed: true, account: 8, suiteName: suite, allowed: { true }))
        XCTAssertEqual(store.dictionary(forKey: key) as? [String: [String: Bool]], prior)
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(store.dictionary(forKey: key) as? [String: [String: Bool]], peer)
        XCTAssertEqual(store.dictionary(forKey: other) as? [String: [String: Bool]], prior)
        XCTAssertFalse(preview.current(defaults: store))
        let operation = UUID()
        let digest = try XCTUnwrap(preview.digest(operation: operation))
        XCTAssertTrue(PersonalSettingsArchive.ImportPreview.verified(account: 7, operation: operation, keys: preview.keys, digest: digest, defaults: store))
        store.set(["5": ["future": true]], forKey: key)
        XCTAssertFalse(PersonalSettingsArchive.ImportPreview.verified(account: 7, operation: operation, keys: preview.keys, digest: digest, defaults: store))
        XCTAssertNil(input.review(defaults: store))
        XCTAssertThrowsError(try PersonalSettingsArchive.capture(7, defaults: store).encoded())
    }

    @MainActor
    func testLegacyAndIndependentStoryReceiptsRestoreWithPeerOverrides() throws {
        let suite = "org.jerkgram.stories." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prefix = "jerkgram.account.7.setting.jerkgram.GhostMode."
        let read = "jerkgram.GhostMode.ReadMessages"
        let stories = "jerkgram.GhostMode.AnonymousStories"
        store.set(true, forKey: prefix + "ReadMessages")
        store.set(["5": [read: false], "7": [read: true]], forKey: prefix + "Exceptions")
        let legacy = try PersonalSettingsArchive.capture(7, defaults: store).encoded()
        let input = try XCTUnwrap(PersonalSettingsArchive.admitted(legacy.data, account: 7, recordCount: 1))
        store.set(false, forKey: prefix + "ReadMessages")
        store.set(false, forKey: prefix + "AnonymousStories")
        let preview = try XCTUnwrap(input.review(defaults: store))
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertTrue(store.bool(forKey: prefix + "AnonymousStories"))
        let peers = try XCTUnwrap(store.dictionary(forKey: prefix + "Exceptions") as? [String: [String: Bool]])
        XCTAssertEqual(peers["5"]?[stories], false)
        XCTAssertEqual(peers["7"]?[stories], true)
        store.set(false, forKey: prefix + "ReadMessages")
        store.set(["5": [read: false], "7": [read: true, stories: false]], forKey: prefix + "Exceptions")
        let split = try PersonalSettingsArchive.capture(7, defaults: store).encoded()
        let current = try XCTUnwrap(PersonalSettingsArchive.admitted(split.data, account: 7, recordCount: 2))
        store.removePersistentDomain(forName: suite)
        let restore = try XCTUnwrap(current.review(defaults: store))
        XCTAssertTrue(restore.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(store.object(forKey: prefix + "ReadMessages") as? Bool, false)
        XCTAssertEqual(store.object(forKey: prefix + "AnonymousStories") as? Bool, true)
        let restored = try XCTUnwrap(store.dictionary(forKey: prefix + "Exceptions") as? [String: [String: Bool]])
        XCTAssertNil(restored["5"]?[stories])
        XCTAssertEqual(restored["7"]?[stories], false)
    }

    @MainActor
    func testRestoredPreferenceFamiliesRoundTripAndRespectReceiptLimit() throws {
        let suite = "org.jerkgram.transfer." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let flags = ["jerkgram.Profile.ShowRegistration", "jerkgram.GhostMode.Enabled", "jerkgram.GhostMode.ScheduledSend",
                     "jerkgram.Messages.SaveEditHistory", "jerkgram.LocalPremium.Enabled", "jerkgram.LocalPremium.SavedTags",
                     "jerkgram.ProtectedContent.Enabled", "jerkgram.Stories.Save", "jerkgram.Gram.LocalBalance.Enabled"]
        let snapshot = PersonalSettingsArchive(accountPeerId: 7, toggles: Dictionary(uniqueKeysWithValues: flags.map { ($0, true) }),
            stringValues: ["jerkgram.DownloadBoost.Mode": "medium", "jerkgram.Stars.LocalBalance.Amount": "23.5",
                           "jerkgram.Gram.LocalBalance.Amount": "1.5"], integerValues: [:])
        let admitted = try XCTUnwrap(PersonalSettingsArchive.admitted(JSONEncoder().encode(snapshot), account: 7))
        let review = try XCTUnwrap(admitted.review(defaults: store))
        XCTAssertEqual(review.keys.count, 12)
        XCTAssertTrue(review.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(PersonalSettingsArchive.capture(7, defaults: store), snapshot)
        XCTAssertEqual(PersonalSettingsArchive.capture(8, defaults: store).count, 0)
        store.set("future", forKey: "jerkgram.account.7.setting.jerkgram.DownloadBoost.Mode")
        XCTAssertNil(admitted.review(defaults: store))
        XCTAssertEqual(store.string(forKey: "jerkgram.account.7.setting.jerkgram.DownloadBoost.Mode"), "future")
    }

    func testRegrantCannotResumeTransferBetweenStores() {
        let grant = PersonalSettingsTransfer.ConfirmationAccess()
        XCTAssertFalse(grant.allowed)
        XCTAssertTrue(grant.receive(true))
        XCTAssertFalse(grant.receive(false))
        XCTAssertFalse(grant.receive(true))
        XCTAssertFalse(grant.allowed)
        let next = PersonalSettingsTransfer.ConfirmationAccess()
        XCTAssertTrue(next.receive(true))
        XCTAssertFalse(grant.allowed)
    }

    @MainActor
    func testPreflightWaitsForPermissionAndCancelsExactlyOnceOnLoss() {
        let access = ValuePromise<Bool>()
        var started = 0
        var stopped = 0
        var completed = 0
        var permitted: (() -> Bool)?
        var deliver: (() -> Void)?
        let work: Signal<Int, NoError> = PersonalSettingsTransfer.preflight(access: access.get()) { allowed in
            permitted = allowed
            return Signal { subscriber in
                started += 1
                deliver = { subscriber.putNext(1) }
                return ActionDisposable { stopped += 1 }
            }
        }
        let task = work.startStrict(next: { _ in XCTFail("Stale result") }, completed: { completed += 1 })
        XCTAssertEqual(started, 0)
        access.set(true)
        access.set(true)
        XCTAssertEqual(started, 1)
        XCTAssertEqual(permitted?(), true)
        access.set(false)
        access.set(true)
        deliver?()
        task.dispose()
        XCTAssertEqual(permitted?(), false)
        XCTAssertEqual(started, 1)
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(completed, 1)
    }

    @MainActor
    func testPreflightDisposalAndSynchronousResults() {
        let access = ValuePromise<Bool>(true)
        var permitted: (() -> Bool)?
        let pending: Signal<Int, NoError> = PersonalSettingsTransfer.preflight(access: access.get()) { allowed in
            permitted = allowed
            return .never()
        }
        let task = pending.startStrict()
        XCTAssertEqual(permitted?(), true)
        task.dispose()
        XCTAssertEqual(permitted?(), false)
        // The archive namespace may change before SharedAccountContext emits.
        var sameOwner = true
        var send: (() -> Void)?
        var settled = 0
        let revoked: Signal<Int, NoError> = PersonalSettingsTransfer.preflight(
            access: access.get(), ownsArchive: { sameOwner }
        ) { allowed in
            permitted = allowed
            return Signal { subscriber in
                send = { subscriber.putNext(9) }
                return EmptyDisposable
            }
        }
        let stale = revoked.startStrict(next: { _ in XCTFail("Stale archive") }, completed: { settled += 1 })
        XCTAssertEqual(permitted?(), true)
        sameOwner = false
        XCTAssertEqual(permitted?(), false)
        send?()
        XCTAssertEqual(settled, 1)
        stale.dispose()

        for granted in [false, true] {
            access.set(granted)
            var results: [Int] = []
            var completed = 0
            let work: Signal<Int, NoError> = PersonalSettingsTransfer.preflight(access: access.get()) { allowed in
                XCTAssertTrue(granted && allowed())
                return .single(42)
            }
            let read = work.startStrict(next: { results.append($0) }, completed: { completed += 1 })
            read.dispose()
            XCTAssertEqual(results, granted ? [42] : [])
            XCTAssertEqual(completed, 1)
        }
    }

    @MainActor
    func testRetentionPayloadMustMatchAccountPathVersionAndDescriptor() throws {
        let suite = "org.jerkgram.transfer." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let bytes = Data(#"{"schemaVersion":1,"accountPeerId":7,"accountPolicy":{"historyDuration":"days7","mediaByteLimit":"megabytes500","archiveSecretChats":false},"chatOverrides":[{"chatPeerId":90,"captureEnabled":false}]}"#.utf8)
        let key = "jerkgram.retention.account.7"
        store.set(bytes, forKey: key)
        let archive = PersonalSettingsArchive.capture(7, defaults: store)
        XCTAssertEqual(archive.count, 1)
        let files = try archive.encoded()
        let policy = try XCTUnwrap(files.retention)
        func read(_ relativePath: String, records: Int, role: String) throws -> PersonalSettingsArchive? {
            let reader = DocumentArchiveReader(settingsAccount: 7, cancelled: { false })
            func consume(_ path: String, _ bytes: Data) {
                XCTAssertTrue(reader.begin(path))
                XCTAssertTrue(bytes.withUnsafeBytes { reader.append($0) })
                XCTAssertTrue(reader.end())
            }
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: files.manifest) as? [String: Any])
            var groups = try XCTUnwrap(json["accounts"] as? [[String: Any]])
            var payloads = try XCTUnwrap(groups[0]["payloads"] as? [[String: Any]])
            payloads[1]["recordCount"] = records
            payloads[1]["component"] = role
            payloads[1]["relativePath"] = relativePath
            groups[0]["payloads"] = payloads
            json["accounts"] = groups
            consume(relativePath, policy)
            consume(files.path, files.data)
            consume("manifest.json", try JSONSerialization.data(withJSONObject: json))
            guard case .inventoryMatched = reader.result() else { return nil }
            return reader.settings
        }
        let path = "accounts/7/retention.json"
        XCTAssertNil(try read(path, records: 1, role: "retentionPolicies"))
        XCTAssertNil(try read("accounts/8/retention.json", records: 2, role: "retentionPolicies"))
        XCTAssertNil(try read(path, records: 2, role: "other"))
        let admitted = try XCTUnwrap(read(path, records: 2, role: "retentionPolicies"))
        XCTAssertEqual(archive, admitted)
        store.removeObject(forKey: key)
        let preview = try XCTUnwrap(admitted.review(defaults: store))
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(PersonalSettingsArchive.capture(7, defaults: store), archive)
        XCTAssertNil(store.object(forKey: "jerkgram.retention.account.8"))
    }

    // Independent wire fixture, not produced by PersonalSettingsArchive.encoded().
    func testBuild203MultiAccountSettingsOnlyAdmission() throws {
        let reader = DocumentArchiveReader(settingsAccount: 7, cancelled: { false })
        func consume(_ path: String, _ bytes: Data) {
            XCTAssertTrue(reader.begin(path))
            XCTAssertTrue(bytes.withUnsafeBytes { reader.append($0) })
            XCTAssertTrue(reader.end())
        }
        var accounts: [[String: Any]] = []
        for id in [8, 7] {
            let payload = Data(#"{"accountPeerId":\#(id),"toggles":{"jerkgram.Glass.Enabled":\#(id == 8)},"stringValues":{},"integerValues":{},"globalToggles":{"unrelated":true}}"#.utf8)
            let path = "accounts/\(id)/settings.json"
            let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            let descriptor: [String: Any] = ["relativePath": path, "component": "settingsSnapshot",
                                            "uncompressedBytes": payload.count, "recordCount": 2, "sha256": sha]
            accounts.append(["accountPeerId": id, "payloads": [descriptor]])
            consume(path, payload)
        }
        let manifest: [String: Any] = ["accounts": accounts, "schemaVersion": 2, "createdAtMs": 123]
        consume("manifest.json", try JSONSerialization.data(withJSONObject: manifest))
        guard case .inventoryMatched = reader.result() else { return XCTFail() }
        XCTAssertEqual(reader.settings?.accountPeerId, 7)
        XCTAssertEqual(reader.settings?.toggles, [self.master: false])
        XCTAssertEqual(reader.settings?.count, 1)
    }

    func testProtectedProfileArchiveRequiresCodeAndOwnerBeforePreview() throws {
        EngineTempBox.initializeShared(basePath: NSTemporaryDirectory() + "ProtectedArchiveTests",
                                      processType: "tests", launchSpecificId: Int64(Date().timeIntervalSince1970 * 1000))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let code = DocumentRecoveryCode()
        XCTAssertEqual(DocumentRecoveryCode(" \n" + code.value + "\n")?.value, code.value)
        XCTAssertNil(DocumentRecoveryCode("not a recovery code"))
        var profiles = JerkgramPortableProfiles(owner: 7)
        let key = "jerkgram.ProfileHistory.V11G.7.10"
        let snapshot = JerkgramObservedProfileSnapshotV11G(observedAt: 123, displayName: "Test", username: nil,
                                                           about: nil, avatarResourceId: nil, emojiStatus: "")
        let bytes = try JSONEncoder().encode(JerkgramObservedProfileHistoryV11G(current: snapshot, events: []))
        try profiles.admit(key: key, peer: 10, data: bytes)
        XCTAssertThrowsError(try profiles.admit(key: key, peer: 11, data: bytes))
        var settings = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false], stringValues: [:], integerValues: [:])
        settings.includeRetentionForHistory()
        let messages = DocumentMessageHistory(owner: 7)
        let edit = DocumentMessageHistory.Version(text: "first", observed: 100, date: nil, entities: nil)
        let last = DocumentMessageHistory.Version(text: "last", observed: nil, date: "92", entities: nil)
        try messages.collect(chat: 8, namespace: 0, message: 9, sender: nil, current: last, deleted: true, original: edit, edits: [edit, edit, edit])
        XCTAssertEqual(messages.count, 4)
        let observation = DocumentMessageHistory.Event(schemaVersion: 1, accountPeerId: 7, chatPeerId: 8,
            eventId: "profile-1", sequence: 1, kind: "profileSnapshot", senderPeerId: nil,
            messageNamespace: nil, messageId: nil, observedAtMs: 42,
            payload: .init(text: "Profile", previousText: nil, metadata: [:]))
        XCTAssertTrue(try messages.merge(JSONEncoder().encode([observation]), declared: 1, allowed: { true }))
        XCTAssertEqual(messages.count, 5)
        let database = DocumentProfileHistory.Source { add in
            for index in Int64(1)...257 {
                try add(JerkgramProfileArchiveRow(table: "events", identity: "first:events:\(index)", values: [
                    .integer(index), .integer(10), .integer(12), .text("baseline"), .text("user"),
                    .bytes(bytes), .bytes(Data()), .null, .null, .null
                ]))
            }
        }
        let archive = try XCTUnwrap(settings.verifiedArchive(in: root, profiles: profiles, history: messages,
            database: database, recoveryCode: code, cancelled: { false }))
        let invalidEntries: [(String?, DocumentArchiveInspection)] = [(nil, .cancelled), ("bad", .invalidRecoveryCode)]
        for (entry, expected) in invalidEntries {
            let settled = self.expectation(description: "settle recovery prompt")
            let work = readDocumentArchiveCopy(archive, settingsAccount: 7, requestCode: { .single(entry) })
            let task = work.startStrict(next: { inspection, contents in
                XCTAssertEqual(inspection, expected)
                XCTAssertNil(contents)
                settled.fulfill()
            })
            self.wait(for: [settled], timeout: 10)
            task.dispose()
        }
        for (account, entered, valid) in [(7, code, true), (8, code, false), (7, DocumentRecoveryCode(), false)] {
            let reader = DocumentArchiveReader(settingsAccount: Int64(account), cancelled: { false })
            let scratch = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            let result = reader.inspectProtected(archive, code: entered, scratchDirectory: scratch)
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("inner.zip").path))
            if valid {
                guard case .inventoryMatched(3, 5, _, _) = result else { return XCTFail() }
                let observer = try XCTUnwrap(reader.contents?.observer)
                var rows: [JerkgramProfileArchiveRow] = []
                try observer.read(allowed: { true }) { rows.append($0) }
                XCTAssertEqual(rows.count, 258)
                XCTAssertEqual(rows.first?.table, "legacy_sources")
                XCTAssertEqual(rows.last?.identity, "first:events:257")
                XCTAssertEqual(rows.last?.values[5], .bytes(bytes))
                XCTAssertThrowsError(try observer.read(allowed: { false }) { _ in XCTFail() })
                XCTAssertEqual(reader.settings, settings)
                XCTAssertEqual(reader.profiles, profiles)
                XCTAssertTrue(messages.matches(reader.history))
                XCTAssertFalse(reader.skippedHistory)
                let owner = DocumentImportJournal.Owner(recordId: -17, peerId: 7, isTesting: false)
                let local = DocumentHistoryStore(base: root, owner: owner)
                let restored = try XCTUnwrap(reader.history)
                try local.install(restored, allowed: { true })
                let review = try XCTUnwrap(local.review(allowed: { true }))
                try local.install(restored, allowed: { true })
                let reopened = DocumentHistoryStore(base: root, owner: owner)
                XCTAssertEqual(try reopened.review(allowed: { true }), review)
                XCTAssertTrue(try messages.matches(reopened.export(legacyRoot: root, allowed: { true })))
                let second = DocumentHistoryStore(base: root, owner: .init(recordId: 20, peerId: 7, isTesting: false))
                XCTAssertNil(try second.review(allowed: { true }))
                XCTAssertThrowsError(try second.remove(review, allowed: { true }))
            } else {
                XCTAssertEqual(result, .failed)
                XCTAssertNil(reader.contents)
            }
        }
        let file = try FileHandle(forWritingTo: archive)
        try file.truncate(atOffset: 32)
        try file.close()
        let reader = DocumentArchiveReader(settingsAccount: 7, cancelled: { false })
        XCTAssertEqual(reader.inspectProtected(archive, code: code, scratchDirectory: root), .failed)
        XCTAssertNil(reader.contents)
    }

    func testDetachedMediaResumesAfterFirstPublicationAndRoundTripsProtectedArchive() throws {
        EngineTempBox.initializeShared(basePath: NSTemporaryDirectory() + "DetachedMediaTests",
                                      processType: "tests", launchSpecificId: Int64(Date().timeIntervalSince1970 * 1000))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = DocumentImportJournal.Owner(recordId: -17, peerId: 7, isTesting: false)
        let store = DocumentHistoryStore(base: root, owner: owner).media
        let payload = Data(repeating: 5, count: 600_000)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        func descriptor(_ path: String, checksum: String) -> DocumentArchiveMedia {
            return .init(owner: 7, path: path, bytes: Int64(payload.count), sha256: checksum, modified: 90)
        }
        // Original 9310c218 JerkgramNativeRetainedMediaReference.event
        // for these exact bytes, without a clock or a Postbox sequence.
        let reference = try descriptor("8_0_9/doc_alpha_1.opus", checksum: digest).event()
        XCTAssertEqual(reference.eventId, "native-media1-e9e021724716acfbd88e4d0b54bcde7ec43e13ac3675c4a4aab414179625d075")
        XCTAssertEqual(reference.sequence, 0)
        XCTAssertEqual(reference.observedAtMs, 0)
        // Two different original resources can belong to the same retained message.
        let files = ["8_0_9/one.bin", "8_0_9/two.bin"].map { descriptor($0, checksum: digest) }
        for path in ["8_0_9/../x", "08_0_9/file", "8_1_9/file", "8_0_0/file", "12884901889_0_9/file", "8_0_9/.retained-stage-a"] {
            XCTAssertThrowsError(try descriptor(path, checksum: digest).event())
        }
        func staged(_ input: [DocumentArchiveMedia]) throws -> DocumentArchiveMedia.Pending {
            let pending = try XCTUnwrap(DocumentArchiveMedia.Pending.make())
            for file in input {
                try pending.begin(file.path)
                try payload.withUnsafeBytes { try pending.append($0) }
                try pending.end()
            }
            try pending.admit(input)
            return pending
        }
        let yes = { true }
        let first = store.directory.appendingPathComponent(files[0].name)
        let interrupted = try staged(files)
        XCTAssertThrowsError(try store.install(interrupted, allowed: { !FileManager.default.fileExists(atPath: first.path) }))
        let partial = try store.review(allowed: yes)
        XCTAssertEqual(partial.map(\.receipt.file), [files[0]])
        try store.install(interrupted, allowed: yes)
        let committed = try store.review(allowed: yes)
        XCTAssertEqual(committed.count, 2)
        let legacy = root.appendingPathComponent("Jerkgram/accounts/7/events.jsonl")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record = try files[0].event()
        try (JSONEncoder().encode(record) + Data([10])).write(to: legacy)
        let historyStore = DocumentHistoryStore(base: root, owner: owner)
        XCTAssertThrowsError(try historyStore.export(legacyRoot: root, allowed: yes))
        let imported = try historyStore.export(legacyRoot: root, media: [files[0].path: record], allowed: yes)
        XCTAssertEqual(imported.count, 1)
        XCTAssertThrowsError(try historyStore.export(legacyRoot: root, media: [files[0].path: reference], allowed: yes))
        XCTAssertThrowsError(try store.remove(partial, allowed: yes))
        let wrong = DocumentHistoryStore(base: root, owner: .init(recordId: -19, peerId: 7, isTesting: false)).media
        XCTAssertThrowsError(try wrong.remove(committed, allowed: yes))
        XCTAssertThrowsError(try store.install(staged([descriptor(files[0].path, checksum: String(repeating: "0", count: 64))]), allowed: yes))
        XCTAssertEqual(try store.review(allowed: yes), committed)
        var settings = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false], stringValues: [:], integerValues: [:])
        settings.includeRetentionForHistory()
        let code = DocumentRecoveryCode()
        let archive = try XCTUnwrap(settings.verifiedArchive(in: root, profiles: JerkgramPortableProfiles(owner: 7),
            history: imported, restored: committed, recoveryCode: code, cancelled: { false }))
        let reader = DocumentArchiveReader(settingsAccount: 7, cancelled: { false })
        guard case .inventoryMatched = reader.inspectProtected(archive, code: code) else { return XCTFail() }
        XCTAssertFalse(reader.skippedHistory)
        XCTAssertEqual(reader.history?.count, 0)
        let incoming = try XCTUnwrap(reader.contents?.media)
        XCTAssertEqual(Set(incoming.files.map(\.path)), Set(files.map(\.path)))
        try store.install(incoming, allowed: yes)
        XCTAssertEqual(try store.review(allowed: yes), committed)
        try store.remove(committed, allowed: yes)
        XCTAssertTrue(try store.review(allowed: yes).isEmpty)
        try store.install(incoming, allowed: yes)
        let reopened = try store.review(allowed: yes)
        XCTAssertEqual(reopened.count, 2)
        for file in reopened {
            var bytes = Data()
            try file.stream(allowed: yes) { bytes.append($0) }
            XCTAssertEqual(bytes, payload)
        }
        try Data([1]).write(to: reopened[0].folder.appendingPathComponent("payload"))
        XCTAssertThrowsError(try store.remove(reopened, allowed: yes))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reopened[1].folder.path))
    }

    func testCanonicalMediaRequiresLoggedPathAndKeepsCategoryBoundaries() throws {
        EngineTempBox.initializeShared(basePath: NSTemporaryDirectory() + "CanonicalMediaTests",
                                      processType: "tests", launchSpecificId: Int64(Date().timeIntervalSince1970 * 1000))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let base = root.appendingPathComponent("Jerkgram/accounts/7")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("recovered-media"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = base.appendingPathComponent("events.jsonl")
        let path = "accounts/7/recovered-media/фото.jpg"
        let file = base.appendingPathComponent("recovered-media/фото.jpg")
        let bytes = Data(repeating: 3, count: 600_000)
        let owner = DocumentImportJournal.Owner(recordId: -17, peerId: 7, isTesting: false)
        let store = DocumentHistoryStore(base: root, owner: owner)
        let yes = { true }
        let event = DocumentMessageHistory.Event(schemaVersion: 1, accountPeerId: 7, chatPeerId: 8,
            eventId: "old-8", sequence: 22, kind: "deletedMessage", senderPeerId: 7, messageNamespace: 0,
            messageId: 11, observedAtMs: 42, payload: .init(text: "old message", previousText: nil,
                mediaKind: "photo", mediaRelativePath: path, mediaByteCount: Int64(bytes.count), metadata: ["tag": "photo"]))
        let encoded = try JSONEncoder().encode(event)
        let lines = encoded + Data([10])
        try lines.write(to: log)
        try bytes.write(to: file)
        let history = try store.export(legacyRoot: root, allowed: yes)
        XCTAssertEqual(history.legacyMedia, [path])
        let untrusted = DocumentMessageHistory(owner: 7)
        XCTAssertTrue(try untrusted.merge(history.encoded, declared: 1, allowed: yes))
        XCTAssertThrowsError(try DocumentArchiveMedia.withLegacyFile(path, history: untrusted, allowed: yes) { _, _, _ in XCTFail() })
        var settings = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false], stringValues: [:], integerValues: [:])
        settings.includeRetentionForHistory()
        let code = DocumentRecoveryCode()
        let zip = try XCTUnwrap(settings.verifiedArchive(in: root, profiles: JerkgramPortableProfiles(owner: 7),
            history: history, recoveryCode: code, cancelled: { false }))
        let verifier = DocumentArchiveReader(settingsAccount: 7, stageMedia: false, cancelled: { false })
        guard case .inventoryMatched = verifier.inspectProtected(zip, code: code) else { return XCTFail() }
        XCTAssertFalse(verifier.skippedHistory)
        XCTAssertFalse(verifier.matchesExportedMedia([:]))
        XCTAssertNil(verifier.contents)
        let reader = DocumentArchiveReader(settingsAccount: 7, cancelled: { false })
        guard case .inventoryMatched = reader.inspectProtected(zip, code: code) else { return XCTFail() }
        XCTAssertFalse(reader.skippedHistory)
        let imported = try XCTUnwrap(reader.history)
        XCTAssertTrue(history.matches(imported))
        XCTAssertTrue(imported.legacyMedia.isEmpty)
        let media = try XCTUnwrap(reader.contents?.media)
        try store.media.install(media, allowed: yes, beforePublish: { try store.install(imported, allowed: yes) })
        let first = try XCTUnwrap(store.review(allowed: yes))
        try store.clear(first, categories: .init(messages: true, profiles: false, media: false), allowed: yes)
        let kept = try XCTUnwrap(store.review(allowed: yes))
        XCTAssertEqual(kept.footprint.messages, 0)
        XCTAssertEqual(kept.footprint.media, kept.bytes)
        let selection = try store.media.review(allowed: yes)
        XCTAssertEqual(selection.map(\.receipt.file.path), [path])
        var restored = Data()
        try XCTUnwrap(selection.first).stream(allowed: yes) { restored.append($0) }
        XCTAssertEqual(restored, bytes)
        try store.media.remove(selection, allowed: yes)
        try store.clear(kept, categories: .init(messages: false, profiles: false, media: true), allowed: yes)
        XCTAssertNil(try store.review(allowed: yes))
        XCTAssertEqual(try Data(contentsOf: log), lines)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: log)
        XCTAssertThrowsError(try DocumentArchiveMedia.withLegacyFile(path, history: history, allowed: yes) { _, _, _ in XCTFail() })

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(event) + Data([10])
        try original.write(to: log)
        let documents = root.resolvingSymlinksInPath()
        func scan() throws -> DocumentHistoryStore.LegacyReview {
            var review = DocumentHistoryStore.LegacyReview(documents: documents, owner: owner)
            let measured = JerkgramLocalStorageMeasurement.measure(accountDirectory: base.resolvingSymlinksInPath(),
                mediaDirectory: documents.appendingPathComponent("no-attachments"),
                profileDirectory: documents.appendingPathComponent("no-profiles"),
                reviewAccountFile: { try review.record($0, bytes: $1) })
            if measured.incomplete { throw DocumentMessageHistory.Failure.invalid }
            XCTAssertEqual(review.logBytes, measured.messageHistoryBytes)
            XCTAssertEqual(review.mediaBytes, measured.recoveredMediaBytes)
            return review
        }
        XCTAssertThrowsError(try scan())
        try FileManager.default.removeItem(at: file)
        try bytes.write(to: file)
        let messagesOnly = DocumentMessageHistory.Removal(messages: true, profiles: false, media: false)
        let rewrite = try XCTUnwrap(try scan().prepare(owner: owner, categories: messagesOnly, allowed: yes))
        try original.write(to: log, options: .atomic)
        XCTAssertThrowsError(try rewrite(yes))
        XCTAssertEqual(try Data(contentsOf: log), original)
        try XCTUnwrap(try scan().prepare(owner: owner, categories: messagesOnly, allowed: yes))(yes)
        let after = try JSONDecoder().decode(DocumentMessageHistory.Event.self, from: Data(contentsOf: log))
        XCTAssertEqual(after.kind, "recoveredMedia")
        XCTAssertNil(after.payload.text)
        XCTAssertEqual(after.payload.mediaRelativePath, path)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let removeMedia = DocumentMessageHistory.Removal(messages: false, profiles: false, media: true)
        let remove = try XCTUnwrap(try scan().prepare(owner: owner, categories: removeMedia, allowed: yes))
        try bytes.write(to: file, options: .atomic)
        XCTAssertThrowsError(try remove(yes))
        try XCTUnwrap(try scan().prepare(owner: owner, categories: removeMedia, allowed: yes))(yes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: log), Data())
    }

    func testLegacyEncryptedLogAuthenticatesEachRecordForItsOwner() throws {
        let key = SymmetricKey(size: .bits256)
        let json = Data(#"{"eventId":"first"}"#.utf8)
        let combined = try XCTUnwrap(AES.GCM.seal(json, using: key,
            authenticating: Data("Jerkgram.PrivateArchive.v1:7:events".utf8)).combined)
        func frame(_ bytes: Data) -> Data { Data("JG1:".utf8) + bytes.base64EncodedData() + Data([10]) }
        func run(_ data: Data, peer: Int64) throws -> [Data] {
            var stream = DocumentHistoryStore.LegacyFrames()
            var decoded = [Data]()
            for byte in data {
                try stream.receive(Data([byte]), allowed: { true }, opener: {
                    DocumentHistoryStore.LegacyFrames.reader(key: key, peer: peer)
                }, consume: { decoded.append($0) })
            }
            try stream.finish()
            return decoded
        }
        let first = frame(combined)
        XCTAssertEqual(try run(first, peer: 7), [Data([91]) + json + Data([93])])
        XCTAssertThrowsError(try run(first, peer: 8))
        var changed = combined
        changed[changed.endIndex - 1] ^= 1
        XCTAssertThrowsError(try run(first + frame(changed), peer: 7))
        XCTAssertThrowsError(try run(first + first.dropLast(), peer: 7))
        XCTAssertThrowsError(try run(first + json + Data([10]), peer: 7))
    }

    func testNativeZipWriterToStreamingReaderAndAccountAdmission() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let snapshot = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false, self.child: true],
                                               stringValues: [self.style: "bold"], integerValues: [:])
        XCTAssertNil(try snapshot.verifiedArchive(in: root, cancelled: { true }))
        XCTAssertTrue(try fs.contentsOfDirectory(atPath: root.path).isEmpty)
        let archive = try XCTUnwrap(snapshot.verifiedArchive(in: root, cancelled: { false }))
        for id: Int64 in [7, 8] {
            let scratch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fs.createDirectory(at: scratch, withIntermediateDirectories: false)
            let reader = DocumentArchiveReader(settingsAccount: id, cancelled: { false })
            let outcome = reader.inspect(archive, scratchDirectory: scratch)
            if id == 7 {
                guard case .inventoryMatched(2, 1, _, _) = outcome else { return XCTFail() }
                XCTAssertEqual(reader.settings, snapshot)
            } else {
                XCTAssertEqual(outcome, .failed)
                XCTAssertNil(reader.settings)
            }
        }
    }

    func testRealV2EnvelopeChecksAccountDescriptorAndPayloadBeforeAdmission() throws {
        let snapshot = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false, self.child: true], stringValues: [self.style: "bold"], integerValues: [:])
        let files = try snapshot.encoded()
        func read(_ account: Int64, bytes: Data, manifest: Data) -> PersonalSettingsArchive? {
            let reader = DocumentArchiveReader(settingsAccount: account, cancelled: { false })
            for (name, data) in [(files.path, bytes), ("manifest.json", manifest)] {
                XCTAssertTrue(reader.begin(name))
                XCTAssertTrue(data.withUnsafeBytes { reader.append($0) })
                XCTAssertTrue(reader.end())
            }
            XCTAssertNil(reader.settings)
            _ = reader.result()
            if let contents = reader.contents {
                let header = try? JSONSerialization.jsonObject(with: manifest) as? [String: Any]
                let v3 = header?["schemaVersion"] as? Int == 3
                let legacy = !v3 || header?["environment"] == nil
                let en = JerkgramStrings(baseLanguageCode: "en")
                let prompt = contents.importConfirmation(strings: en, recovering: false)
                XCTAssertEqual(prompt, "Apply toggles and retention rules for Telegram ID 7?"
                    + (legacy ? "\n\nThis older format does not record the account environment. Continue only if this archive came from this account on the production (not test) network." : "")
                    + (v3 ? "\n\nHistory and media are added to existing data. If interrupted, import this archive again." : ""))
                let retry = contents.importConfirmation(strings: JerkgramStrings(baseLanguageCode: "ru"), recovering: true)
                XCTAssertTrue(retry.hasPrefix("Применить тумблеры и правила хранения для Telegram ID 7?\n\nПредыдущий импорт мог быть прерван."))
                XCTAssertEqual(retry.contains("Старый формат"), legacy)
                XCTAssertEqual(retry.contains("История и медиа"), v3)
            } else {
                XCTAssertNil(reader.settings)
            }
            return reader.settings
        }
        XCTAssertEqual(read(7, bytes: files.data, manifest: files.manifest), snapshot)
        XCTAssertNil(read(8, bytes: files.data, manifest: files.manifest))
        XCTAssertNil(read(7, bytes: files.data + Data([32]), manifest: files.manifest))
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: files.manifest) as? [String: Any])
        let alteredCount = String(decoding: files.manifest, as: UTF8.self).replacingOccurrences(of: #""recordCount":3"#, with: #""recordCount":0"#)
        XCTAssertNil(read(7, bytes: files.data, manifest: Data(alteredCount.utf8)))
        metadata["environment"] = "test"
        XCTAssertNil(read(7, bytes: files.data, manifest: try JSONSerialization.data(withJSONObject: metadata)))
        let groups = try XCTUnwrap(metadata["accounts"] as? [[String: Any]])
        let descriptor = try XCTUnwrap((groups.first?["payloads"] as? [[String: Any]])?.first)
        metadata["schemaVersion"] = 3
        metadata["accountPeerId"] = 7
        metadata["account"] = groups[0]
        metadata["observer"] = ["accountPeerId": 7]
        metadata["files"] = [["relativePath": files.path, "byteCount": files.data.count, "sha256": try XCTUnwrap(descriptor["sha256"] as? String)]]
        XCTAssertNil(read(7, bytes: files.data, manifest: try JSONSerialization.data(withJSONObject: metadata)))
        metadata.removeValue(forKey: "environment")
        XCTAssertEqual(read(7, bytes: files.data, manifest: try JSONSerialization.data(withJSONObject: metadata)), snapshot)
        metadata["environment"] = "production"
        XCTAssertEqual(read(7, bytes: files.data, manifest: try JSONSerialization.data(withJSONObject: metadata)), snapshot)
        metadata["observer"] = ["accountPeerId": 8]
        XCTAssertNil(read(7, bytes: files.data, manifest: try JSONSerialization.data(withJSONObject: metadata)))
        let renamed = String(decoding: files.manifest, as: UTF8.self).replacingOccurrences(of: "settingsSnapshot", with: "notSettings")
        XCTAssertNil(read(7, bytes: files.data, manifest: Data(renamed.utf8)))
    }

    func testBatchRevocationAndLastMomentEditCannotPublishAPrefix() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prefix = "jerkgram.account.7.setting."
        let incoming = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: true, self.child: true], stringValues: [:], integerValues: [:])
        for revoked in 1 ... 5 {
            store.set(false, forKey: prefix + self.master)
            store.set(false, forKey: prefix + self.child)
            store.set("untouched", forKey: "other")
            let before = try XCTUnwrap(incoming.review(defaults: store))
            var calls = 0
            XCTAssertFalse(before.install(committed: true, account: 7, suiteName: suite) {
                calls += 1
                return calls < revoked
            })
            for key in [self.master, self.child] {
                XCTAssertEqual(store.bool(forKey: prefix + key), revoked == 5)
            }
            XCTAssertEqual(store.string(forKey: "other"), "untouched")
        }
        store.set(false, forKey: prefix + self.master)
        let before = try XCTUnwrap(incoming.review(defaults: store))
        var calls = 0
        XCTAssertFalse(before.install(committed: true, account: 7, suiteName: suite) {
            calls += 1
            if calls == 3 { store.set(false, forKey: prefix + self.child) }
            return true
        })
        XCTAssertFalse(store.bool(forKey: prefix + self.master))
        XCTAssertFalse(store.bool(forKey: prefix + self.child))
    }

    func testConfirmedMergePreservesAbsentFieldsAndRejectsChangedPreview() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prefix = "jerkgram.account.7.setting."
        XCTAssertEqual(PersonalSettingsArchive.capture(7, defaults: store).count, 0)
        store.set(true, forKey: prefix + self.child)
        let incoming = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: false, "unknown": true], stringValues: [self.style: "italic"], integerValues: ["ignore": 1])
        let data = try JSONEncoder().encode(incoming)
        XCTAssertNil(PersonalSettingsArchive.admitted(data, account: 8))
        let accepted = try XCTUnwrap(PersonalSettingsArchive.admitted(data, account: 7))
        let before = try XCTUnwrap(accepted.review(defaults: store))
        XCTAssertFalse(before.install(committed: true, account: 8, suiteName: suite, allowed: { true }))
        XCTAssertTrue(before.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertFalse(before.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertNil(store.object(forKey: prefix + "unknown"))
        let after = PersonalSettingsArchive.capture(7, defaults: store)
        XCTAssertEqual(after.toggles, [self.master: false, self.child: true])
        XCTAssertEqual(after.stringValues, [self.style: "italic"])
        XCTAssertEqual(PersonalSettingsArchive.capture(8, defaults: store).count, 0)
    }

    @MainActor
    func testConfirmationChecksExactTouchedValuesOnly() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prefix = "jerkgram.account.7.setting."
        let incoming = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: true], stringValues: [self.style: "italic"], integerValues: [:])
        for prior in [nil, "future", "é"] as [String?] {
            store.set(prior, forKey: prefix + self.style)
            let before = try XCTUnwrap(incoming.review(defaults: store))
            XCTAssertEqual(before.replacesUnknownStyle, prior != nil)
            store.removeObject(forKey: prefix + self.style)
            let changed = prior == "é" ? "e\u{301}" : "new style"
            store.set(changed, forKey: prefix + self.style)
            XCTAssertFalse(before.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
            XCTAssertNil(store.object(forKey: prefix + self.master))
            XCTAssertEqual(store.string(forKey: prefix + self.style), changed)
            XCTAssertNil(PersonalSettingsArchive.capture(7, defaults: store).stringValues[self.style])
        }
        let key = prefix + self.master
        store.set(0, forKey: key)
        XCTAssertEqual(CFGetTypeID(try XCTUnwrap(store.object(forKey: key) as? NSNumber)), CFNumberGetTypeID())
        XCTAssertNil(incoming.review(defaults: store))
        XCTAssertNil(PersonalSettingsArchive.capture(7, defaults: store).toggles[self.master])

        // Preferences can coalesce numerically equal writes. Verify the
        // actual stored type independently before building the valid fixture.
        store.set(false, forKey: key)
        let afterWrite = try XCTUnwrap(store.object(forKey: key) as? NSNumber)
        if CFGetTypeID(afterWrite) == CFNumberGetTypeID() {
            FileHandle.standardError.write(Data("UserDefaults retained numeric zero after setting false\n".utf8))
            XCTAssertEqual(afterWrite.intValue, 0)
            XCTAssertNil(incoming.review(defaults: store))
            XCTAssertNil(PersonalSettingsArchive.capture(7, defaults: store).toggles[self.master])
        } else {
            XCTAssertEqual(CFGetTypeID(afterWrite), CFBooleanGetTypeID())
            XCTAssertNotNil(incoming.review(defaults: store))
            XCTAssertEqual(PersonalSettingsArchive.capture(7, defaults: store).toggles[self.master], false)
        }

        store.removeObject(forKey: key)
        XCTAssertNil(store.object(forKey: key))
        store.set(false, forKey: key)
        XCTAssertEqual(CFGetTypeID(try XCTUnwrap(store.object(forKey: key) as? NSNumber)), CFBooleanGetTypeID())
        let fresh = try XCTUnwrap(incoming.review(defaults: store))
        store.set(true, forKey: prefix + self.child)
        XCTAssertTrue(fresh.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertTrue(store.bool(forKey: prefix + self.child))
    }

    @MainActor
    func testImportVerifiesReceiptAndNeverRollsBackALaterEdit() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let key = "jerkgram.account.7.setting." + self.master
        store.set(false, forKey: key)
        let incoming = PersonalSettingsArchive(accountPeerId: 7, toggles: [self.master: true], stringValues: [:], integerValues: [:])
        let before = try XCTUnwrap(incoming.review(defaults: store))
        let operation = UUID()
        let digest = try XCTUnwrap(before.digest(operation: operation))
        func matches(_ id: UUID, account: Int64 = 7) -> Bool {
            PersonalSettingsArchive.ImportPreview.verified(account: account, operation: id, keys: before.keys, digest: digest, defaults: store)
        }
        XCTAssertFalse(matches(operation))
        XCTAssertFalse(before.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertFalse(before.install(committed: true, account: 7, suiteName: suite, allowed: { false }))
        XCTAssertFalse(store.bool(forKey: key))
        XCTAssertTrue(before.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        store.set(false, forKey: key)
        XCTAssertFalse(matches(operation))
        store.set(true, forKey: key)
        XCTAssertFalse(before.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertTrue(store.bool(forKey: key))
        XCTAssertTrue(matches(operation))
        XCTAssertFalse(matches(operation, account: 8))
        XCTAssertFalse(matches(UUID()))
        XCTAssertTrue(matches(operation))
        XCTAssertNil(store.object(forKey: "jerkgram.account.8.setting." + self.master))
    }

    func testSettingsOnlyJournalNeverFinishesFullArchive() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let identity = DocumentImportJournal.Owner(recordId: 11, peerId: 42, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: identity, base: base)
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 33, manifestSHA256: String(repeating: "a", count: 64))
        let first = try journal.beginConfirmed(input, replacing: nil)
        XCTAssertThrowsError(try journal.finishSettings(first))
        let reopened = try DocumentImportJournal.settings(owner: identity, base: base)
        XCTAssertEqual(try reopened.pending(), first)
        let second = try reopened.beginConfirmed(input, replacing: first)
        XCTAssertThrowsError(try journal.advance(first, to: .storesApplied))
        let applied = try reopened.advance(second, to: .storesApplied)
        XCTAssertThrowsError(try journal.finish(applied))
        try reopened.finishSettings(applied)
        XCTAssertNil(try journal.pending())
    }

    func testScratchAccountingExcludesCommittedMarkerAliasesAndOtherOwners() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 3, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let inspection = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "1", count: 64))
        let marker = try journal.beginConfirmed(inspection, replacing: nil)
        let data = try JSONEncoder().encode(marker)
        func temp() -> URL { journal.directory.appendingPathComponent(UUID().uuidString + ".tmp") }
        let old = temp()
        try data.write(to: old)
        let alias = temp()
        try fs.createSymbolicLink(at: alias, withDestinationURL: old)
        let other = temp()
        let foreign = DocumentImportJournal.Intent(owner: .init(recordId: 4, peerId: 6, isTesting: false), operationId: UUID(), manifestSHA256: marker.manifestSHA256, phase: .mutationStarted)
        try JSONEncoder().encode(foreign).write(to: other)
        XCTAssertEqual(try journal.reclaim(journal.settingsScratch()).reclaimedBytes, 0)
        let sweep = try journal.reclaim(journal.settingsScratch(now: Date().addingTimeInterval(90000)))
        XCTAssertEqual(sweep.reclaimedBytes, Int64(data.count))
        XCTAssertFalse(fs.fileExists(atPath: old.path))
        XCTAssertTrue(fs.fileExists(atPath: other.path))
        XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: alias.path), old.path)
        XCTAssertEqual(try journal.pending(), marker)
    }

    func testCleanupHonorsPreviewAndRevocationAndLeavesNewFilesUntouched() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let identity = DocumentImportJournal.Owner(recordId: 13, peerId: 97, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: identity, base: base)
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 23, manifestSHA256: String(repeating: "2", count: 64))
        let intent = try journal.beginConfirmed(input, replacing: nil)
        let bytes = try JSONEncoder().encode(intent)
        let old = journal.directory.appendingPathComponent(UUID().uuidString + ".tmp")
        let extra = journal.directory.appendingPathComponent(UUID().uuidString + ".tmp")
        try bytes.write(to: old)
        let future = Date().addingTimeInterval(90000)
        let preview = try journal.settingsScratch(now: future)
        XCTAssertEqual(preview.bytes, Int64(bytes.count))
        XCTAssertTrue(preview.interrupted)
        XCTAssertThrowsError(try journal.reclaim(preview, allowed: { false }))
        try bytes.write(to: extra)
        try bytes.write(to: old, options: .atomic)
        let report = try journal.reclaim(preview)
        XCTAssertTrue(report.incomplete)
        XCTAssertEqual(report.reclaimedBytes, 0)
        XCTAssertEqual(try journal.settingsScratch(now: future).bytes, 2 * Int64(bytes.count))
        let next = try journal.advance(intent, to: .storesApplied)
        XCTAssertThrowsError(try journal.reclaim(preview))
        XCTAssertEqual(try journal.pending(), next)
    }

    func testLastPermissionCheckCannotOverwriteOrRemoveAReplacement() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "1", count: 64))
        let marker = journal.directory.appendingPathComponent("production-7.json")
        let foreign = Data("foreign".utf8)
        var checks = 0
        XCTAssertThrowsError(try journal.beginConfirmed(input, replacing: nil, allowed: {
            checks += 1
            if checks == 2 { try? foreign.write(to: marker, options: .atomic) }
            return true
        }))
        XCTAssertEqual(try Data(contentsOf: marker), foreign)
        try fs.removeItem(at: marker)
        let intent = try journal.beginConfirmed(input, replacing: nil)
        let tmp = journal.directory.appendingPathComponent(UUID().uuidString + ".tmp")
        try JSONEncoder().encode(intent).write(to: tmp)
        let preview = try journal.settingsScratch(now: Date().addingTimeInterval(90000))
        checks = 0
        let sweep = try journal.reclaim(preview, allowed: {
            checks += 1
            if checks == 3 { try? foreign.write(to: tmp, options: .atomic) }
            return true
        })
        XCTAssertTrue(sweep.incomplete)
        XCTAssertEqual(sweep.reclaimedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: tmp), foreign)
        let applied = try journal.advance(intent, to: .storesApplied)
        XCTAssertThrowsError(try journal.finishSettings(applied, allowed: {
            try? foreign.write(to: marker, options: .atomic)
            return true
        }))
        XCTAssertEqual(try Data(contentsOf: marker), foreign)
    }

    func testFolderOnlyPayloadNeverResetsSettingsOrTreatsEmptyAsDeletion() throws {
        func legacy(_ json: String) throws -> Data {
            return try JSONSerialization.data(withJSONObject: [
                "accountPeerId": 7, "toggles": [:] as [String: Bool],
                "stringValues": [:] as [String: String], "integerValues": [:] as [String: Int],
                "localChatFolders": Data(json.utf8).base64EncodedString()
            ] as [String: Any])
        }
        let bytes = try legacy(#"{"folders":[{"id":-2,"t":1,"title":"Folder","categories":1,"excludeMuted":0,"excludeRead":0,"excludeArchived":0,"includePeers":[7],"pinnedPeers":[],"excludePeers":[]}],"visibleOrder":[0,-2]}"#)
        let snapshot = try XCTUnwrap(PersonalSettingsArchive.admitted(bytes, account: 7))
        XCTAssertEqual(snapshot.settingsCount, 0)
        XCTAssertEqual(snapshot.count, 1)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encoded().manifest) as? [String: Any])
        XCTAssertEqual(manifest["environment"] as? String, "production")
        let groups = try XCTUnwrap(manifest["accounts"] as? [[String: Any]])
        let records = try XCTUnwrap(groups.first?["payloads"] as? [[String: Any]])
        XCTAssertEqual(records.first?["recordCount"] as? Int, 0)
        XCTAssertNil(PersonalSettingsArchive.admitted(bytes, account: 8))
        XCTAssertEqual(PersonalSettingsArchive.admitted(try snapshot.encoded().data, account: 7), snapshot)
        let empty = try legacy(#"{"folders":[],"visibleOrder":[0]}"#)
        XCTAssertNil(PersonalSettingsArchive.admitted(empty, account: 7))
        let policy = try JSONEncoder().encode(JerkgramRetentionConfiguration(accountPeerId: 7))
        let full = try XCTUnwrap(PersonalSettingsArchive.admitted(empty, account: 7, recordCount: 0, retention: (policy, 1)))
        XCTAssertEqual(full.localChatFolders?.count, 0)
        XCTAssertTrue(full.hasOrganization)
        let missing = PersonalSettingsArchive(accountPeerId: 7, toggles: [:], stringValues: [:], integerValues: [:])
        let old = try XCTUnwrap(PersonalSettingsArchive.admitted(missing.encoded().data, account: 7, recordCount: 0, retention: (policy, 1)))
        XCTAssertFalse(old.hasOrganization)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "jerkgram.account.7.setting." + self.child)
        let before = PersonalSettingsArchive.capture(7, defaults: defaults)
        let importPreview = try XCTUnwrap(snapshot.review(defaults: defaults))
        XCTAssertTrue(importPreview.keys.isEmpty)
        XCTAssertTrue(importPreview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertEqual(PersonalSettingsArchive.capture(7, defaults: defaults), before)
    }

    #if os(iOS) && !targetEnvironment(simulator)
    func testUnprotectedCommittedMarkerCannotAuthorizeRecoveryOnDevice() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "1", count: 64))
        let marker = try journal.beginConfirmed(input, replacing: nil)
        let url = journal.directory.appendingPathComponent("production-7.json")
        let bytes = try Data(contentsOf: url)
        try fs.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        let reopened = try XCTUnwrap(DocumentImportJournal.existingSettings(owner: owner, base: base))
        XCTAssertThrowsError(try reopened.pending())
        XCTAssertThrowsError(try reopened.advance(marker, to: .storesApplied))
        XCTAssertThrowsError(try reopened.beginConfirmed(input, replacing: marker))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    #endif

    func testReplacedDirectoryCannotInheritPendingImport() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let inspection = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "1", count: 64))
        let marker = try journal.beginConfirmed(inspection, replacing: nil)
        let moved = base.appendingPathComponent("prior")
        try fs.moveItem(at: journal.directory, to: moved)
        try fs.copyItem(at: moved, to: journal.directory)
        XCTAssertThrowsError(try journal.pending())
        XCTAssertThrowsError(try journal.advance(marker, to: .storesApplied))
        XCTAssertThrowsError(try journal.settingsScratch())
        XCTAssertEqual(try DocumentImportJournal(directory: moved, owner: owner).pending(), marker)
        XCTAssertEqual(try DocumentImportJournal.settings(owner: owner, base: base).pending(), marker)
    }

    func testEmbeddedTagsRequireSameOwnerAndEnvironment() throws {
        func legacy(_ peer: Int64, testing: Bool) throws -> Data {
            let tags = try JSONSerialization.data(withJSONObject: [
                "schema": 1, "peer": peer, "testing": testing,
                "tags": [["id": UUID().uuidString.lowercased(), "name": "Read"]],
                "memberships": [] as [String]
            ] as [String: Any])
            return try JSONSerialization.data(withJSONObject: [
                "accountPeerId": 7, "toggles": [self.master: false],
                "stringValues": [:] as [String: String], "integerValues": [:] as [String: Int],
                "localSavedTags": tags.base64EncodedString()
            ] as [String: Any])
        }
        let snapshot = try XCTUnwrap(PersonalSettingsArchive.admitted(try legacy(7, testing: false), account: 7))
        XCTAssertEqual(snapshot.localSavedTags?.count, 1)
        XCTAssertEqual(PersonalSettingsArchive.admitted(try snapshot.encoded().data, account: 7), snapshot)
        XCTAssertNil(PersonalSettingsArchive.admitted(try legacy(8, testing: false), account: 7))
        XCTAssertNil(PersonalSettingsArchive.admitted(try legacy(7, testing: true), account: 7))
    }

    @MainActor
    func testBuild203SharedChoicesRestoreToTheConfirmedAccountOnly() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let shared = ["jerkgram.LocalPremium.Enabled": true, "jerkgram.LocalPremium.AppIcons": false]
        let folderKey = "jerkgram.UnlockDefaultChatFolder"
        for (key, flag) in shared {
            store.set(!flag, forKey: key)
            store.set(!flag, forKey: "jerkgram.account.8.setting." + key)
        }
        func archive(_ scoped: [String: Bool]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["accountPeerId": 7, "toggles": scoped, "globalToggles": shared,
                "stringValues": [String: String](), "integerValues": [String: Int64]()])
        }
        let incoming = try XCTUnwrap(PersonalSettingsArchive.admitted(try archive([folderKey: false]), account: 7, recordCount: 3))
        XCTAssertTrue(incoming.hasLegacySharedChoices)
        XCTAssertEqual(incoming.omittedPreferences, 0)
        let preview = try XCTUnwrap(incoming.review(defaults: store))
        XCTAssertFalse(preview.install(committed: false, account: 7, suiteName: suite, allowed: { true }))
        XCTAssertTrue(preview.install(committed: true, account: 7, suiteName: suite, allowed: { true }))
        let snapshot = PersonalSettingsArchive.capture(7, defaults: store)
        XCTAssertEqual(snapshot.toggles[folderKey], false)
        for (key, value) in shared {
            XCTAssertEqual(snapshot.toggles[key], value)
            XCTAssertEqual(store.object(forKey: key) as? Bool, !value)
            XCTAssertEqual(store.object(forKey: "jerkgram.account.8.setting." + key) as? Bool, !value)
            XCTAssertNil(PersonalSettingsArchive.admitted(try archive([key: value]), account: 7))
            XCTAssertNil(PersonalSettingsArchive.admitted(try archive([key: !value]), account: 7))
        }
        XCTAssertFalse(snapshot.hasLegacySharedChoices)
        XCTAssertNil(snapshot.globalToggles)
    }

    func testWireCountPrecedesAccountFilteringAndCannotPromoteGlobalOptions() throws {
        let data = Data(#"{"accountPeerId":7,"toggles":{"jerkgram.Glass.Enabled":false,"unused":true},"stringValues":{},"integerValues":{"legacy":5},"globalToggles":{"jerkgram.Glass.Enabled":true}}"#.utf8)
        for incorrect in [0, 1, 3, 5] {
            XCTAssertNil(PersonalSettingsArchive.admitted(data, account: 7, recordCount: incorrect))
        }
        let result = try XCTUnwrap(PersonalSettingsArchive.admitted(data, account: 7, recordCount: 4))
        XCTAssertEqual(result.toggles, [self.master: false])
        XCTAssertTrue(result.integerValues.isEmpty)
        XCTAssertNil(result.globalToggles)
        XCTAssertEqual(result.omittedPreferences, 3)
        let exported = try result.encoded().data
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        XCTAssertNil(keys["omittedPreferences"])
        XCTAssertNil(keys["globalToggles"])
        XCTAssertEqual(PersonalSettingsArchive.admitted(exported, account: 7, recordCount: 1)?.omittedPreferences, 0)
        XCTAssertEqual(result.count, 1)
    }

    func testInterruptedPhasesSurviveReopenWithoutReplayingOrClearingAnything() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let id = DocumentImportJournal.Owner(recordId: 19, peerId: 3, isTesting: false)
        let original = try DocumentImportJournal.settings(owner: id, base: base)
        let input = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 8, manifestSHA256: String(repeating: "f", count: 64))
        var intent = try original.beginConfirmed(input, replacing: nil)
        for phase in [DocumentImportJournal.Intent.Phase.mutationStarted, .storesApplied, .foldersApplied] {
            if intent.phase != phase {
                var checks = 0
                XCTAssertThrowsError(try original.advance(intent, to: phase, allowed: {
                    checks += 1
                    return checks == 1
                }))
                XCTAssertEqual(checks, 2)
                XCTAssertEqual(try original.pending(), intent)
                intent = try original.advance(intent, to: phase)
            }
            if phase == .storesApplied {
                XCTAssertThrowsError(try original.finishSettings(intent, allowed: { false }))
            }
            let reopened = try DocumentImportJournal.settings(owner: id, base: base)
            let preview = try reopened.settingsScratch()
            XCTAssertEqual(preview.phase, phase)
            XCTAssertEqual(try reopened.reclaim(preview).reclaimedBytes, 0)
            XCTAssertEqual(try reopened.pending(), intent)
            XCTAssertThrowsError(try reopened.beginConfirmed(input, replacing: nil))
        }
        XCTAssertThrowsError(try original.finish(intent, allowed: { false }))
        XCTAssertEqual(try original.pending(), intent)
        try original.finish(intent)
        XCTAssertNil(try original.settingsScratch().phase)

        // An interrupted cross-store clear records the selection, never
        // permission to clear anything on the next launch.
        typealias Journal = DocumentImportJournal
        XCTAssertNil(try Journal.pendingClear(owner: id, base: base))
        XCTAssertTrue(Journal.canTransfer(owner: id, base: base))
        let (first, partial) = try Journal.beginClear(owner: id, base: base, selecting: ["media", "messages"],
                                                     replacing: nil, allowed: { true })
        XCTAssertEqual(try Journal.pendingClear(owner: id, base: base), partial)
        XCTAssertFalse(Journal.canTransfer(owner: id, base: base))
        XCTAssertThrowsError(try first.finishClear(partial, allowed: { false }))
        XCTAssertThrowsError(try Journal.beginClear(owner: id, base: base, selecting: ["profiles"], replacing: nil, allowed: { true }))
        let (second, retry) = try Journal.beginClear(owner: id, base: base, selecting: ["messages"],
                                                     replacing: partial, allowed: { true })
        XCTAssertThrowsError(try first.finishClear(partial, allowed: { true }))
        try second.finishClear(retry, allowed: { true })
        let remaining = try XCTUnwrap(Journal.pendingClear(owner: id, base: base))
        XCTAssertEqual(remaining.pendingCategories, ["media"])
        XCTAssertFalse(Journal.canTransfer(owner: id, base: base))
        XCTAssertTrue(remaining.selectedCategories.isEmpty)
        let foreign = Journal.Owner(recordId: id.recordId, peerId: 99, isTesting: false)
        XCTAssertThrowsError(try Journal.pendingClear(owner: foreign, base: base))
        XCTAssertThrowsError(try Journal.beginClear(owner: foreign, base: base, selecting: ["profiles"], replacing: nil, allowed: { true }))
        let empty = JerkgramLocalStorageMeasurement()
        var interrupted = empty
        interrupted.incomplete = true
        XCTAssertTrue(interrupted.reviewedEmpty(in: remaining.pendingCategories).isEmpty)
        let retryCategories = empty.reviewedEmpty(in: remaining.pendingCategories)
        XCTAssertEqual(retryCategories, ["media"])
        let (last, completed) = try Journal.beginClear(owner: id, base: base, selecting: retryCategories,
                                                       replacing: remaining, allowed: { true })
        try last.finishClear(completed, allowed: { true })
        XCTAssertTrue(Journal.canTransfer(owner: id, base: base))
        XCTAssertNil(try Journal.pendingClear(owner: id, base: base))

        let file = first.directory.appendingPathComponent("production-13.json")
        var future = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(partial)) as? [String: Any])
        future["unknown"] = true
        let bytes = try JSONSerialization.data(withJSONObject: future)
        try bytes.write(to: file)
        XCTAssertThrowsError(try Journal.pendingClear(owner: id, base: base))
        XCTAssertFalse(Journal.canTransfer(owner: id, base: base))
        XCTAssertThrowsError(try Journal.beginClear(owner: id, base: base, selecting: ["media"], replacing: nil, allowed: { true }))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testReadOnlyStorageDoesNotCreateRootOrFollowAliasesAndStopsOnRevocation() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = DocumentImportJournal.Owner(recordId: 7, peerId: 7, isTesting: false)
        try fs.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: base) }
        XCTAssertNil(try DocumentImportJournal.existingSettings(owner: id, base: base))
        XCTAssertTrue(try fs.contentsOfDirectory(atPath: base.path).isEmpty)
        let journal = try DocumentImportJournal.settings(owner: id, base: base)
        XCTAssertNotNil(try DocumentImportJournal.existingSettings(owner: id, base: base))
        XCTAssertThrowsError(try journal.settingsScratch(allowed: { false }))
        let moved = base.appendingPathComponent("moved")
        try fs.moveItem(at: journal.directory, to: moved)
        try fs.createSymbolicLink(at: journal.directory, withDestinationURL: moved)
        XCTAssertThrowsError(try DocumentImportJournal.existingSettings(owner: id, base: base))
        XCTAssertThrowsError(try journal.settingsScratch())
        XCTAssertTrue(try fs.contentsOfDirectory(atPath: moved.path).isEmpty)
    }

    func testRevocationDuringStagingKeepsPriorInterruptedIntent() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let inspection = DocumentArchiveInspection.inventoryMatched(version: 2, files: 1, bytes: 42, manifestSHA256: String(repeating: "1", count: 64))
        let first = try journal.beginConfirmed(inspection, replacing: nil)
        let previous = try journal.advance(first, to: .storesApplied)
        let before = try fs.contentsOfDirectory(atPath: journal.directory.path)
        var checks = 0
        XCTAssertThrowsError(try journal.beginConfirmed(inspection, replacing: previous, allowed: {
            checks += 1
            return checks == 1
        }))
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(try journal.pending(), previous)
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: journal.directory.path), before)
    }

    func testScratchSeparatesUnverifiedBytesFromOwnedFilesAndRejectsLateCancellation() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let bad = journal.directory.appendingPathComponent(UUID().uuidString + ".tmp")
        try Data("invalid".utf8).write(to: bad)
        let foreign = DocumentImportJournal.Intent(owner: .init(recordId: 8, peerId: 5, isTesting: false),
            operationId: UUID(), manifestSHA256: String(repeating: "a", count: 64), phase: .mutationStarted)
        let other = journal.directory.appendingPathComponent(UUID().uuidString + ".tmp")
        try JSONEncoder().encode(foreign).write(to: other)
        let future = Date().addingTimeInterval(90000)
        let preview = try journal.settingsScratch(now: future)
        XCTAssertTrue(preview.scanFailed)
        XCTAssertFalse(preview.hasMore)
        XCTAssertEqual(preview.eligibleBytes, 0)
        XCTAssertEqual(try journal.reclaim(preview).reclaimedBytes, 0)
        var calls = 0
        XCTAssertThrowsError(try journal.settingsScratch(now: future, allowed: {
            calls += 1
            return calls < 3
        }))
        XCTAssertTrue(fs.fileExists(atPath: bad.path))
        XCTAssertTrue(fs.fileExists(atPath: other.path))
    }

    func testScratchBatchAdvancesPastUnrelatedEntriesAndPinsDirectory() throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: base) }
        let owner = DocumentImportJournal.Owner(recordId: 7, peerId: 5, isTesting: false)
        let journal = try DocumentImportJournal.settings(owner: owner, base: base)
        let other = try DocumentImportJournal.settings(owner: owner, base: base.appendingPathComponent("other"))
        let data = try JSONEncoder().encode(DocumentImportJournal.Intent(owner: owner, operationId: UUID(),
            manifestSHA256: String(repeating: "a", count: 64), phase: .mutationStarted))
        for index in 0 ..< 129 {
            try Data().write(to: journal.directory.appendingPathComponent("foreign-\(index)"))
            try data.write(to: journal.directory.appendingPathComponent(UUID().uuidString + ".tmp"))
        }
        let now = Date().addingTimeInterval(90000)
        let batch = try journal.settingsScratch(now: now)
        XCTAssertTrue(batch.incomplete)
        XCTAssertFalse(batch.scanFailed)
        XCTAssertTrue(batch.hasMore)
        XCTAssertEqual(batch.eligibleBytes, Int64(data.count * 129))
        XCTAssertEqual(batch.bytes, Int64(data.count * 128))
        XCTAssertThrowsError(try other.reclaim(batch))
        let sweep = try journal.reclaim(batch)
        XCTAssertFalse(sweep.incomplete)
        XCTAssertEqual(sweep.reclaimedBytes, batch.bytes)
        let last = try journal.settingsScratch(now: now)
        XCTAssertFalse(last.incomplete)
        XCTAssertEqual(last.eligibleBytes, batch.eligibleBytes - sweep.reclaimedBytes)
        XCTAssertEqual(try journal.reclaim(last).reclaimedBytes, Int64(data.count))
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: journal.directory.path).count, 129)
    }
}
