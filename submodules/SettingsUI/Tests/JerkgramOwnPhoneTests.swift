import Foundation
import XCTest
@testable import SettingsUI

final class JerkgramOwnPhoneTests: XCTestCase {
    @MainActor
    func testIsolatedChoiceSurvivesAppearanceChangesAndReopening() throws {
        let suite = "OwnPhone." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = JerkgramOwnPhonePreference(accountPeerId: 7, defaults: defaults)
        let second = JerkgramOwnPhonePreference(accountPeerId: 8, defaults: defaults)
        XCTAssertFalse(first.hidden)
        var changes: [Bool] = []
        let token = first.observeChanges { changes.append(first.hidden) }
        first.setHidden(true)
        first.setHidden(true)
        first.refresh()
        XCTAssertTrue(JerkgramOwnPhonePreference(accountPeerId: 7, defaults: defaults).hidden)
        XCTAssertFalse(second.hidden)
        XCTAssertEqual(changes, [true])
        XCTAssertEqual(JerkgramOwnPhonePreference.keepTitle(language: "ru-RU"), "Оставить текущий номер")
        XCTAssertEqual(JerkgramOwnPhonePreference.keepTitle(language: "en"), "Keep Current Number")
        first.setHidden(false)
        token.dispose()
        first.setHidden(true)
        XCTAssertEqual(changes, [true, false])
        XCTAssertNil(defaults.object(forKey: "jerkgram.Appearance.HideOwnPhone"))
    }
}
