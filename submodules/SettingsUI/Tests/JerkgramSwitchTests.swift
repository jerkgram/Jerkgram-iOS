import Foundation
import SwiftSignalKit
import XCTest
@testable import SettingsUI

final class JerkgramSwitchTests: XCTestCase {
    private final class RefusingDefaults: UserDefaults {
        var refuse = true
        private(set) var writes = 0

        override func set(_ value: Bool, forKey defaultName: String) {
            self.writes += 1
            if !self.refuse {
                super.set(value, forKey: defaultName)
            }
        }
    }

    @MainActor
    func testRejectedAndRepeatedMemoryWritesKeepBothPagesOnConfirmedValue() throws {
        let suite = "RAM." + UUID().uuidString
        let defaults = try XCTUnwrap(RefusingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = JerkgramMemoryPreference(accountPeerId: 7, defaults: defaults)
        var first: [Bool] = []
        var second: [Bool] = []
        let a = preference.changes.startStrict(next: { first.append($0) })
        let b = preference.changes.startStrict(next: { second.append($0) })
        defer {
            a.dispose()
            b.dispose()
        }
        preference.setEnabled(true)
        XCTAssertFalse(preference.current)
        XCTAssertEqual(first, [false])
        defaults.refuse = false
        preference.setEnabled(true)
        preference.setEnabled(true)
        preference.refresh()
        XCTAssertTrue(preference.current)
        XCTAssertEqual(defaults.writes, 2)
        defaults.refuse = true
        preference.setEnabled(false)
        XCTAssertTrue(preference.current)
        XCTAssertEqual(first, [false, true])
        XCTAssertEqual(second, first)
        XCTAssertTrue(JerkgramMemoryPreference(accountPeerId: 7, defaults: defaults).current)
        XCTAssertFalse(JerkgramMemoryPreference(accountPeerId: 8, defaults: defaults).current)
    }

    @MainActor
    func testUsageRejectsWithoutPublishingAndRechecksOnReturn() throws {
        let suite = "Usage." + UUID().uuidString
        let defaults = try XCTUnwrap(RefusingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = JerkgramUsagePreference(defaults: defaults)
        var values: [Bool] = []
        let token = preference.changes.startStrict(next: { values.append($0) })
        defer { token.dispose() }
        preference.set(true)
        XCTAssertFalse(preference.current)
        XCTAssertEqual(values, [false])
        defaults.refuse = false
        defaults.set(true, forKey: "jerkgram.telemetry.anonymous.enabled")
        preference.refresh()
        preference.refresh()
        XCTAssertEqual(values, [false, true])
        preference.set(false)
        XCTAssertEqual(values, [false, true, false])
    }
}
