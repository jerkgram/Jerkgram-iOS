import Foundation
import XCTest
@testable import TelegramCore

final class JerkgramLoginSelectionTests: XCTestCase {
    private typealias Login = JerkgramGhostModePolicy.Login
    private let main = Login(recordId: -17, testingEnvironment: false)
    private let other = Login(recordId: 19, testingEnvironment: false)
    private let test = Login(recordId: -17, testingEnvironment: true)
    private let pending = "jerkgram.SafeLogin.PendingAccount.V1"
    private let prefix = "jerkgram.account.81.setting."
    private let suite = "org.jerkgram.tests.login.\(UUID().uuidString)"
    private lazy var defaults = DroppingDefaults(suiteName: suite)!
    private lazy var policy = JerkgramGhostModePolicy(defaults: defaults)

    private final class DroppingDefaults: UserDefaults {
        var droppedKey: String?
        override func set(_ value: Bool, forKey key: String) {
            if droppedKey != key { super.set(value, forKey: key) }
        }
        override func set(_ value: Any?, forKey key: String) {
            if droppedKey != key { super.set(value, forKey: key) }
        }
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testBotLoginChecksIdentityAndRejectsUnsafeServerMessages() {
        typealias SignIn = JerkgramBotSignInError
        XCTAssertEqual(SignIn.peer("42:synthetic"), 42)
        for value in ["", "42", "42:", "00042:synthetic", "-1:synthetic", "9223372036854775808:x"] {
            XCTAssertNil(SignIn.peer(value))
        }
        for kind in ["PHONE", "USER", "NETWORK"] {
            XCTAssertEqual(SignIn.migration("\(kind)_MIGRATE_5"), 5)
            XCTAssertNil(SignIn.migration("\(kind)_MIGRATE_-1"))
        }
        XCTAssertEqual(SignIn.rejection("FLOOD_WAIT_3"), .floodWait)
        XCTAssertEqual(SignIn.rejection("ACCESS_TOKEN_INVALID"), .invalidToken)
        XCTAssertEqual(SignIn.rejection("BOT_TOKEN_INVALID"), .invalidToken)
        XCTAssertEqual(SignIn.rejection("SERVER_ERROR"), .rpc("SERVER_ERROR"))
        XCTAssertEqual(SignIn.rejection("42:synthetic"), .unavailable)
        XCTAssertEqual(SignIn.rejection("untrusted response"), .unavailable)
    }

    func testChangeNumberOnlyUpdatesRegisteredOwnerAndPreservesSavedFlags() {
        policy.selectBeforeLogin(main, enabled: true)
        let active = policy.retain(accountPeerId: 81)
        let testAccount = policy.retain(accountPeerId: -81)
        withExtendedLifetime((active, testAccount)) {
            defaults.droppedKey = prefix + JerkgramGhostFlag.presence.rawValue
            policy.toggleForNumberChange(accountPeerId: 81)
            XCTAssertTrue(policy.selection(accountPeerId: 81).flags.isEmpty)
            XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
            defaults.droppedKey = nil
            policy.toggleForNumberChange(accountPeerId: 81)
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: 81, flag: .readMessages))
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: 81, flag: .typingActions))
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: 81, flag: .presence))
            XCTAssertFalse(policy.masterEnabled(accountPeerId: -81))
            policy.update(accountPeerId: 81, flags: [.presence: false, .recordingActions: true])
            policy.toggleForNumberChange(accountPeerId: 81)
            XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
            policy.toggleForNumberChange(accountPeerId: 81)
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: 81, flag: .recordingActions))
            XCTAssertFalse(policy.shouldSuppress(accountPeerId: 81, flag: .presence))
            XCTAssertEqual(policy.selectedBeforeLogin(main), true)
            defaults.set("unsupported", forKey: prefix + JerkgramGhostFlag.presence.rawValue)
            policy.toggleForNumberChange(accountPeerId: 81)
            XCTAssertFalse(policy.isReady(accountPeerId: 81))
            XCTAssertEqual(defaults.string(forKey: prefix + JerkgramGhostFlag.presence.rawValue), "unsupported")
        }
        policy.toggleForNumberChange(accountPeerId: 90)
        XCTAssertNil(defaults.object(forKey: "jerkgram.account.90.setting.jerkgram.GhostMode.Enabled"))
    }

    func testIndependentStoryReceiptsMigrateOncePerAccountAndPeer() {
        let owner: Int64 = 222
        let root = "jerkgram.account.222.setting."
        let read = JerkgramGhostFlag.readMessages.rawValue
        let stories = JerkgramGhostFlag.anonymousStories.rawValue
        let peers = JerkgramGhostExceptionsSnapshot.key
        defaults.set(true, forKey: root + "jerkgram.GhostMode.Enabled")
        defaults.set(true, forKey: root + read)
        defaults.set(["17": [read: false], "18": [read: true]], forKey: root + peers)
        withExtendedLifetime(policy.retain(accountPeerId: owner)) {
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: owner, flag: .anonymousStories))
            XCTAssertFalse(policy.shouldSuppress(accountPeerId: owner, peerId: 17, flag: .anonymousStories))
            XCTAssertNil(defaults.object(forKey: root + stories))
            for key in [peers, stories] {
                defaults.droppedKey = root + key
                policy.update(accountPeerId: owner, flags: [.readMessages: false])
                XCTAssertTrue(policy.shouldSuppress(accountPeerId: owner, flag: .readMessages))
                XCTAssertNil(defaults.object(forKey: root + stories))
            }
            defaults.droppedKey = nil
            policy.update(accountPeerId: owner, flags: [.readMessages: false],
                peerOverrides: [17: [.readMessages: .suppress], 18: [.anonymousStories: .inherit]])
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: owner, peerId: 17, flag: .readMessages))
            XCTAssertFalse(policy.shouldSuppress(accountPeerId: owner, peerId: 17, flag: .anonymousStories))
            XCTAssertFalse(policy.shouldSuppress(accountPeerId: owner, flag: .readMessages))
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: owner, flag: .anonymousStories))
            policy.update(accountPeerId: owner, flags: [.anonymousStories: false])
        }
        let restored = JerkgramGhostModePolicy(defaults: defaults)
        withExtendedLifetime(restored.retain(accountPeerId: owner)) {
            XCTAssertTrue(restored.shouldSuppress(accountPeerId: owner, peerId: 18, flag: .readMessages))
            XCTAssertFalse(restored.shouldSuppress(accountPeerId: owner, peerId: 18, flag: .anonymousStories))
        }
    }

    func testOpeningAndCancellationDoNotConfigureAnAccount() {
        XCTAssertEqual(policy.selectedBeforeLogin(main), false)
        XCTAssertTrue((defaults.persistentDomain(forName: suite) ?? [:]).isEmpty)
        let active = policy.retain(accountPeerId: 66)
        withExtendedLifetime(active) {
            for _ in 0 ..< 20 {
                policy.selectBeforeLogin(main, enabled: true)
                XCTAssertEqual(policy.selectedBeforeLogin(main), true)
                XCTAssertEqual(policy.selectedBeforeLogin(other), false)
                XCTAssertFalse(policy.shouldSuppress(accountPeerId: 66, flag: .presence))
                policy.selectBeforeLogin(main, enabled: false)
            }
        }
        XCTAssertNil(defaults.object(forKey: pending))
        withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
            XCTAssertFalse(policy.selection(accountPeerId: 81).enabled)
            XCTAssertTrue(policy.selection(accountPeerId: 81).flags.isEmpty)
        }
        XCTAssertTrue((defaults.persistentDomain(forName: suite) ?? [:]).isEmpty)
    }

    func testSameRecordAfterRecreationAndOnlyOneConsumption() {
        policy.selectBeforeLogin(main, enabled: true)
        let reopened = JerkgramGhostModePolicy(defaults: defaults)
        XCTAssertEqual(reopened.selectedBeforeLogin(main), true)
        for registration in [
            reopened.retain(accountPeerId: 35, login: other),
            reopened.retain(accountPeerId: ~81, login: test),
            reopened.retain(accountPeerId: ~82, login: main),
            reopened.retain(accountPeerId: 81)
        ] {
            withExtendedLifetime(registration) {
                XCTAssertEqual(reopened.selectedBeforeLogin(main), true)
            }
        }
        for id: Int64 in [35, ~81, ~82, 81] {
            XCTAssertFalse(reopened.masterEnabled(accountPeerId: id))
        }
        withExtendedLifetime(reopened.retain(accountPeerId: 81, login: main)) {
            XCTAssertNil(defaults.object(forKey: pending))
            for flag in JerkgramGhostFlag.allCases {
                XCTAssertEqual(reopened.shouldSuppress(accountPeerId: 81, flag: flag), flag != .scheduledSend)
                if flag == .scheduledSend {
                    XCTAssertNil(defaults.object(forKey: prefix + flag.rawValue))
                } else {
                    XCTAssertEqual(defaults.object(forKey: prefix + flag.rawValue) as? Bool, true)
                }
            }
            reopened.update(accountPeerId: 81, flags: [.readMessages: false])
            XCTAssertTrue(reopened.shouldSuppress(accountPeerId: 81, flag: .anonymousStories))
            reopened.update(accountPeerId: 81, masterEnabled: false)
            withExtendedLifetime(reopened.retain(accountPeerId: 81, login: main)) {
                XCTAssertFalse(reopened.shouldSuppress(accountPeerId: 81, flag: .presence))
            }
        }
        XCTAssertFalse(reopened.isReady(accountPeerId: 81))
        withExtendedLifetime(reopened.retain(accountPeerId: 85, login: main)) {
            XCTAssertFalse(reopened.masterEnabled(accountPeerId: 85))
        }
    }

    func testReplacementAndLateCancellationAreScopedToOneRecord() {
        policy.selectBeforeLogin(main, enabled: true)
        policy.selectBeforeLogin(test, enabled: true)
        policy.selectBeforeLogin(main, enabled: false)
        XCTAssertEqual(policy.selectedBeforeLogin(test), true)
        XCTAssertEqual(policy.selectedBeforeLogin(main), false)
        withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
            XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
        }
        withExtendedLifetime(policy.retain(accountPeerId: ~81, login: test)) {
            XCTAssertTrue(policy.shouldSuppress(accountPeerId: ~81, flag: .presence))
        }
        XCTAssertNil(defaults.object(forKey: pending))
        XCTAssertNil(defaults.object(forKey: prefix + JerkgramGhostFlag.presence.rawValue))
    }

    func testExplicitOffExceptionsAndUnsupportedValuesSurvive() {
        let cases: [(String, Any)] = [
            ("jerkgram.GhostMode.Enabled", false),
            ("jerkgram.GhostMode.Enabled", "unknown"),
            (JerkgramGhostFlag.presence.rawValue, 1),
            (JerkgramGhostFlag.readMessages.rawValue, false),
            (JerkgramGhostFlag.presence.rawValue, true),
            (JerkgramGhostFlag.typingActions.rawValue, true),
            (JerkgramGhostFlag.recordingActions.rawValue, true),
            (JerkgramGhostExceptionsSnapshot.key, ["17": [JerkgramGhostFlag.typingActions.rawValue: false]]),
            (JerkgramGhostExceptionsSnapshot.key, ["17": ["future": true]])
        ]
        for (key, value) in cases {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(value, forKey: prefix + key)
            let before = defaults.persistentDomain(forName: suite)! as NSDictionary
            policy.selectBeforeLogin(main, enabled: true)
            withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
                XCTAssertFalse(policy.shouldSuppress(accountPeerId: 81, flag: .presence))
            }
            XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
        }
    }

    func testMalformedPendingOwnerAndUnattributedLegacyKeysAreNeverAdopted() {
        defaults.set(true, forKey: "jerkgram.SafeLogin.GhostModeEnabled")
        defaults.set(true, forKey: JerkgramGhostFlag.presence.rawValue)
        XCTAssertEqual(policy.selectedBeforeLogin(main), false)
        for invalid: Any in [true, 1, "test/01", "production/-17", "main/-17/", "applying1/test/-17/81", "applying1/main/-17/081", "applying1/main/-17/0", ["future": "v2"]] {
            defaults.set(invalid, forKey: pending)
            let before = defaults.persistentDomain(forName: suite)! as NSDictionary
            XCTAssertNil(policy.selectedBeforeLogin(main))
            policy.selectBeforeLogin(main, enabled: true)
            policy.selectBeforeLogin(other, enabled: false)
            withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
                XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
            }
            XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
        }
    }

    func testMissingWriteDoesNotEnablePartialSelectionAndReopenRetries() {
        policy.selectBeforeLogin(main, enabled: true)
        defaults.droppedKey = pending
        withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
            XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
            XCTAssertNil(defaults.object(forKey: prefix + JerkgramGhostFlag.presence.rawValue))
        }
        defaults.droppedKey = nil
        let expected = JerkgramGhostFlag.allCases.filter { $0 != .scheduledSend }
        for key in ["jerkgram.GhostMode.Enabled"] + expected.map(\.rawValue) {
            defaults.removePersistentDomain(forName: suite)
            policy.selectBeforeLogin(main, enabled: true)
            defaults.droppedKey = prefix + key
            withExtendedLifetime(policy.retain(accountPeerId: 81, login: main)) {
                XCTAssertFalse(policy.masterEnabled(accountPeerId: 81))
                XCTAssertEqual(policy.selectedBeforeLogin(main), true)
            }
            defaults.droppedKey = nil
            // A partially applied login has an authoritative peer now. Even
            // the same login record must not finish it for a different peer.
            let wrongPeer = JerkgramGhostModePolicy(defaults: defaults)
            withExtendedLifetime(wrongPeer.retain(accountPeerId: 82, login: main)) {
                XCTAssertFalse(wrongPeer.masterEnabled(accountPeerId: 82))
                XCTAssertNil(defaults.object(forKey: "jerkgram.account.82.setting." + JerkgramGhostFlag.presence.rawValue))
                XCTAssertEqual(wrongPeer.selectedBeforeLogin(main), true)
            }
            let reopened = JerkgramGhostModePolicy(defaults: defaults)
            withExtendedLifetime(reopened.retain(accountPeerId: 81, login: main)) {
                XCTAssertTrue(reopened.shouldSuppress(accountPeerId: 81, flag: .presence))
                XCTAssertEqual(reopened.selection(accountPeerId: 81).flags, Dictionary(uniqueKeysWithValues: expected.map { ($0, true) }))
                XCTAssertFalse(reopened.shouldSuppress(accountPeerId: 81, flag: .scheduledSend))
                XCTAssertEqual(reopened.selectedBeforeLogin(main), false)
            }
        }
    }
}
