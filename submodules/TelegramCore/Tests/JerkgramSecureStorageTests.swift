// Intended for an iOS app-side XCTest target importing JerkgramCore.
// These fixtures use synthetic random owners and a temporary container only.
#if os(iOS)
import Foundation
import XCTest
import Security
import CryptoKit
import JerkgramCore

final class JerkgramSecureStorageTests: XCTestCase {
    private func account() -> Int64 { Int64.random(in: 1_000_000_000 ... Int64.max) }

    private func event(_ owner: Int64, _ sequence: Int64, chat: Int64 = 10) -> JerkgramCanonicalEvent {
        JerkgramCanonicalEvent(accountPeerId: owner, chatPeerId: chat, eventId: .random(),
            sequence: sequence, kind: .deletedMessage, senderPeerId: nil,
            messageNamespace: 0, messageId: Int32(sequence), observedAtMs: sequence,
            payload: .init(text: "synthetic-private-history"))
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func file(_ root: URL, _ owner: Int64, _ name: String = "events.jsonl") -> URL {
        root.appendingPathComponent("accounts").appendingPathComponent(String(owner)).appendingPathComponent(name)
    }

    private func legacy(_ root: URL, _ owner: Int64, _ bytes: Data) throws {
        let url = file(root, owner)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    @discardableResult private func deleteFixtureKey(_ owner: Int64) -> OSStatus {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Jerkgram.PrivateArchive.AEAD.v1",
            kSecAttrAccount as String: String(owner), kSecAttrSynchronizable as String: false]
        return SecItemDelete(query as CFDictionary)
    }

    private func installFixtureKey(_ owner: Int64) throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Jerkgram.PrivateArchive.AEAD.v1",
            kSecAttrAccount as String: String(owner), kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return key
    }

    private func encryptedFixture(_ event: JerkgramCanonicalEvent, key: SymmetricKey) throws -> Data {
        let plaintext = try JSONEncoder().encode(event)
        let aad = Data("Jerkgram.PrivateArchive.v1:\(event.accountPeerId):events".utf8)
        let combined = try XCTUnwrap(AES.GCM.seal(plaintext, using: key, authenticating: aad).combined)
        return Data("JG1:".utf8) + combined.base64EncodedData() + Data([10])
    }

    func testPlaintextReplacementAndPagingKeepProtection() throws {
        let root = try root()
        let owner = account()
        defer { deleteFixtureKey(owner) }
        let first = event(owner, 1)
        var bytes = try JSONEncoder().encode(first)
        bytes.append(10)
        try legacy(root, owner, bytes)
        let store = JerkgramJSONLEventStore(rootURL: root)
        XCTAssertEqual(try store.events(accountPeerId: owner, chatPeerId: nil), [first])
        let second = event(owner, 2)
        try store.append(second)
        XCTAssertEqual(try store.eventPage(accountPeerId: owner, chatPeerId: 10), [second, first])
        for name in ["events.jsonl", "events.index.jsonl"] {
            let url = file(root, owner, name)
            let raw = try Data(contentsOf: url)
            XCTAssertTrue(raw.starts(with: Data("{".utf8)))
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, name == "events.index.jsonl")
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        }
        try store.replaceAtomically(accountPeerId: owner, events: [second])
        XCTAssertEqual(try store.events(accountPeerId: owner, chatPeerId: nil), [second])
        XCTAssertEqual(try file(root, owner).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        XCTAssertEqual(try store.archiveEventsForExport(accountPeerId: owner, maximumPlaintextBytes: 1024 * 1024), [second])
        XCTAssertThrowsError(try store.archiveEventsForExport(accountPeerId: owner, maximumPlaintextBytes: 1))
    }

    func testAuthenticatedCheckpointMigrationThenOrdinaryReopenWithoutKey() throws {
        let owner = account()
        let original = try root(), reopened = try root()
        defer { deleteFixtureKey(owner) }
        let first = event(owner, 1), second = event(owner, 2)
        let key = try installFixtureKey(owner)
        let encrypted = try encryptedFixture(first, key: key) + encryptedFixture(second, key: key)
        try legacy(original, owner, encrypted)
        let store = JerkgramJSONLEventStore(rootURL: original)
        XCTAssertEqual(try store.events(accountPeerId: owner, chatPeerId: nil), [first, second])
        let ordinary = try Data(contentsOf: file(original, owner))
        XCTAssertTrue(ordinary.starts(with: Data("{".utf8)))
        XCTAssertEqual(deleteFixtureKey(owner), errSecSuccess)
        try legacy(reopened, owner, ordinary)
        let portable = JerkgramJSONLEventStore(rootURL: reopened)
        XCTAssertEqual(try portable.events(accountPeerId: owner, chatPeerId: nil), [first, second])
        try portable.append(event(owner, 3))
        XCTAssertEqual(try portable.events(accountPeerId: owner, chatPeerId: nil).count, 3)
    }

    func testTruncatedCheckpointFilePreservedEvenWithAvailableKey() throws {
        let owner = account(), root = try root()
        defer { deleteFixtureKey(owner) }
        let first = event(owner, 1), key = try installFixtureKey(owner)
        let bytes = try encryptedFixture(first, key: key) + Data("JG1:partial".utf8)
        try legacy(root, owner, bytes)
        let store = JerkgramJSONLEventStore(rootURL: root)
        XCTAssertThrowsError(try store.events(accountPeerId: owner, chatPeerId: nil))
        XCTAssertThrowsError(try store.append(event(owner, 2)))
        XCTAssertThrowsError(try store.replaceAtomically(accountPeerId: owner, events: []))
        XCTAssertEqual(try Data(contentsOf: file(root, owner)), bytes)
    }

    func testMissingKeyOnReopenNeverOverwritesCanonicalFile() throws {
        let owner = account()
        let original = try root()
        let reopened = try root()
        let event = event(owner, 1)
        let key = try installFixtureKey(owner)
        let raw = try encryptedFixture(event, key: key)
        try legacy(original, owner, raw)
        try legacy(reopened, owner, raw)
        XCTAssertEqual(deleteFixtureKey(owner), errSecSuccess)
        let store = JerkgramJSONLEventStore(rootURL: reopened)
        XCTAssertThrowsError(try store.events(accountPeerId: owner, chatPeerId: nil))
        XCTAssertThrowsError(try store.replaceAtomically(accountPeerId: owner, events: []))
        XCTAssertThrowsError(try store.append(event))
        XCTAssertEqual(try Data(contentsOf: file(reopened, owner)), raw)
    }

    func testIncompleteLegacyRecordRemainsByteExactAndOtherAccountWorks() throws {
        let root = try root()
        let owner = account(), secondOwner = account()
        defer { deleteFixtureKey(owner); deleteFixtureKey(secondOwner) }
        let first = event(owner, 1)
        var bytes = try JSONEncoder().encode(first)
        bytes.append(10); bytes.append(contentsOf: Data("{".utf8))
        try legacy(root, owner, bytes)
        let store = JerkgramJSONLEventStore(rootURL: root)
        XCTAssertThrowsError(try store.events(accountPeerId: owner, chatPeerId: nil))
        XCTAssertThrowsError(try store.appendBatchRecovering([event(owner, 2)]))
        XCTAssertThrowsError(try store.replaceAtomically(accountPeerId: owner, events: []))
        XCTAssertEqual(try Data(contentsOf: file(root, owner)), bytes)

        let other = event(secondOwner, 1)
        try store.append(other)
        XCTAssertEqual(try store.events(accountPeerId: secondOwner, chatPeerId: nil), [other])
        XCTAssertEqual(try Data(contentsOf: file(root, owner)), bytes)
    }
}
#endif
