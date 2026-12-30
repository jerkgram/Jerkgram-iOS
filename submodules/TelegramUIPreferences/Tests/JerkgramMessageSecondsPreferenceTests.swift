import Foundation
import XCTest
import SwiftSignalKit
@testable import TelegramUIPreferences

final class JerkgramMessageSecondsPreferenceTests: XCTestCase {
    private final class Owner: JerkgramMessageSecondsProviding {
        let jerkgramMessageSeconds: JerkgramMessageSecondsPreference

        init(_ id: Int64, defaults: UserDefaults) {
            self.jerkgramMessageSeconds = JerkgramMessageSecondsPreference(accountPeerId: id, defaults: defaults)
        }
    }

    private let suite = "MessageSeconds." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: self.suite)!
    private let legacy = "jerkgram.Appearance.MessageSeconds"

    override func tearDown() {
        self.defaults.removePersistentDomain(forName: self.suite)
        super.tearDown()
    }

    func testStoredChoiceIsScopedAndDoesNotMutateLegacyProjection() {
        self.defaults.set(true, forKey: self.legacy)
        let first = Owner(11, defaults: self.defaults)
        let second = Owner(12, defaults: self.defaults)
        let preference = JerkgramMessageSecondsPreference.forContext(first)
        XCTAssertFalse(preference.current)
        preference.setEnabled(true)
        XCTAssertTrue(Owner(11, defaults: self.defaults).jerkgramMessageSeconds.current)
        XCTAssertFalse(JerkgramMessageSecondsPreference.forContext(second).current)
        preference.setEnabled(false)
        XCTAssertTrue(self.defaults.bool(forKey: self.legacy))
        XCTAssertFalse(Owner(11, defaults: self.defaults).jerkgramMessageSeconds.current)
    }

    func testRefreshAfterMigrationAndRestorePublishesOnceBeforeLayoutReads() {
        let key = "jerkgram.account.42.setting." + self.legacy
        self.defaults.set("malformed", forKey: key)
        let preference = Owner(42, defaults: self.defaults).jerkgramMessageSeconds
        var observed: [Bool] = []
        let token = preference.changes.start(next: {
            XCTAssertEqual(preference.current, $0)
            observed.append($0)
        })
        self.defaults.set(true, forKey: key)
        preference.refresh()
        preference.refresh()
        preference.setEnabled(true)
        self.defaults.set(false, forKey: key)
        preference.setEnabled(false)
        token.dispose()
        preference.setEnabled(true)
        XCTAssertEqual(observed, [false, true, false])
        XCTAssertTrue(preference.current)
    }

    func testBackgroundReaderDoesNotRequireMainQueueOrRetainAccount() {
        var owner: Owner? = Owner(11, defaults: self.defaults)
        weak var weakOwner = owner
        let preference = JerkgramMessageSecondsPreference.forContext(owner!)
        preference.setEnabled(true)
        owner = nil
        XCTAssertNil(weakOwner)
        let read = self.expectation(description: "layout read")
        DispatchQueue.global().async {
            XCTAssertTrue(preference.current)
            read.fulfill()
        }
        self.wait(for: [read], timeout: 2.0)
    }

    func testUnrelatedContextStaysNative() {
        let preference = JerkgramMessageSecondsPreference.forContext(NSObject())
        preference.setEnabled(true)
        XCTAssertFalse(preference.current)
    }

    func testExplicitOffSurvivesLegacyRetryWithoutRepublishing() {
        let preference = Owner(11, defaults: self.defaults).jerkgramMessageSeconds
        let key = "jerkgram.account.11.setting." + self.legacy
        var observed: [Bool] = []
        let token = preference.changes.startStrict(next: { observed.append($0) })
        defer { token.dispose() }
        XCTAssertNil(self.defaults.object(forKey: key))
        preference.setEnabled(false)
        preference.setEnabled(false)
        XCTAssertEqual(self.defaults.object(forKey: key) as? Bool, false)
        XCTAssertEqual(observed, [false])
    }
}

final class GroupVisibilityTests: XCTestCase {
    func testExplicitOffDoesNotLeaveKeysAvailableForMigration() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = JerkgramGroupVisibility(accountPeerId: 7, defaults: defaults)
        let prefix = "jerkgram.account.7.setting.jerkgram.Messages."
        var events = 0
        let token = preference.changes.startStrict(next: { _ in events += 1 })
        defer { token.dispose() }
        XCTAssertNil(defaults.object(forKey: prefix + "HideBlockedMessages"))
        preference.setMessages(false)
        XCTAssertNil(defaults.object(forKey: prefix + "HideBlockedReactions"))
        preference.setReactions(false)
        XCTAssertEqual(defaults.object(forKey: prefix + "HideBlockedMessages") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: prefix + "HideBlockedReactions") as? Bool, false)
        XCTAssertEqual(events, 1)
    }

    func testIndependentDefaultOffChoicesAndArchiveRefresh() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = JerkgramGroupVisibility(accountPeerId: 7, defaults: defaults)
        let second = JerkgramGroupVisibility(accountPeerId: 8, defaults: defaults)
        var events = 0
        let subscription = first.changes.startStrict(next: { _ in events += 1 })
        defer { subscription.dispose() }
        XCTAssertFalse(first.current.messages)
        XCTAssertFalse(first.current.reactions)
        first.setMessages(true)
        first.setMessages(true)
        first.setReactions(true)
        first.setMessages(false)
        XCTAssertEqual(events, 4)
        XCTAssertFalse(first.current.messages)
        XCTAssertTrue(first.current.reactions)
        XCTAssertFalse(second.current.reactions)
        XCTAssertEqual(JerkgramGroupVisibility(accountPeerId: 7, defaults: defaults).current, first.current)
        defaults.set(false, forKey: "jerkgram.account.7.setting.jerkgram.Messages.HideBlockedReactions")
        first.refresh()
        first.refresh()
        XCTAssertEqual(events, 5)
        XCTAssertFalse(first.current.reactions)
    }
}
