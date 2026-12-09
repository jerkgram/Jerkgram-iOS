import Foundation
import XCTest
@testable import TelegramCore

final class JerkgramLegacyPresenceClearTests: XCTestCase {
    func testClearRemovesOnlyAttributedLegacyHistory() {
        let suite = "org.example.jg.test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Could not create isolated defaults fixture")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let selected = ["jerkgram.PresenceHistory1.101.42", "GhostBase.PresenceHistory1.101.43", "Jerkgram.PresenceHistory1.101.44"]
        let retained = ["jerkgram.PresenceHistory1.1010.42", "jerkgram.PresenceHistory1.202.42", "jerkgram.PresenceGlobal1.KnownUser.101.42", "jerkgram.PresenceHistory1.101.unknown"]
        for key in selected + retained { defaults.set(Data([1, 2, 3]), forKey: key) }
        jerkgramClearLegacyPresenceHistory(accountPeerId: 101, defaults: defaults)
        for key in selected { XCTAssertNil(defaults.object(forKey: key)) }
        for key in retained { XCTAssertEqual(defaults.data(forKey: key), Data([1, 2, 3])) }
    }
}
