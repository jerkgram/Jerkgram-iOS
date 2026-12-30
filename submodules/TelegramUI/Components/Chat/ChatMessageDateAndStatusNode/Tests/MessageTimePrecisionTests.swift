import Foundation
import XCTest
import AccountContext
import SwiftSignalKit
import TelegramUIPreferences
import TelegramCore
import TelegramPresentationData
@testable import ChatMessageDateAndStatusNode

final class MessageTimePrecisionTests: XCTestCase {
    private func localTime(hour: Int) throws -> Int32 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 1, day: 17, hour: hour, minute: 4, second: 7)))
        return Int32(date.timeIntervalSince1970)
    }

    func testOnlyUncapturedCompactTimesReadAccountState() throws {
        let timestamp = try self.localTime(hour: 13)
        let format = PresentationDateTimeFormat(timeFormat: .military, dateFormat: .dayFirst, dateSeparator: ".", dateSuffix: "", requiresFullYear: false, decimalSeparator: ",", groupingSeparator: " ")
        var reads = 0
        func read() -> Bool {
            reads += 1
            return true
        }
        func time(_ value: Int32, fullDate: Bool, captured: Bool?) -> String {
            return messageStatusTimeText(timestamp: value, dateTimeFormat: format, fullDate: fullDate, captured: captured, fallback: read())
        }
        XCTAssertEqual(time(timestamp, fullDate: false, captured: false), "13:04")
        XCTAssertEqual(time(timestamp, fullDate: false, captured: true), "13:04:07")
        for captured: Bool? in [true, false, nil] {
            XCTAssertEqual(time(timestamp, fullDate: true, captured: captured), "13:04")
            XCTAssertEqual(time(scheduleWhenOnlineTimestamp, fullDate: false, captured: captured), "         ")
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(time(timestamp, fullDate: false, captured: nil), "13:04:07")
        XCTAssertEqual(reads, 1)
    }

    func testTwelveHourStatusRetainsNativeSpacingAtMidnightAndNoon() throws {
        for (hour, period) in [(0, "AM"), (12, "PM")] {
            let timestamp = try self.localTime(hour: hour)
            let format = PresentationDateTimeFormat()
            XCTAssertEqual(messageStatusTimeText(timestamp: timestamp, dateTimeFormat: format, fullDate: false, captured: true, fallback: false), "12:04:07\u{00a0}\(period)")
            XCTAssertEqual(messageStatusTimeText(timestamp: timestamp, dateTimeFormat: format, fullDate: true, captured: true, fallback: false), "12:04\u{00a0}\(period)")
        }
    }

    func testHistoryTransitionDetectsPrecisionChangesWithoutNewPresentation() throws {
        func data(_ captured: Bool?) -> ChatMessageItemAssociatedData {
            return ChatMessageItemAssociatedData(
                automaticDownloadPeerType: .group, automaticDownloadPeerId: nil, automaticDownloadNetworkType: .wifi,
                availableReactions: nil, availableMessageEffects: nil, savedMessageTags: nil, defaultReaction: nil,
                areStarReactionsEnabled: false, isPremium: false, accountPeer: nil, compactMessageSeconds: captured
            )
        }
        let suite = "MessageTimePrecision." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = JerkgramMessageSecondsPreference(accountPeerId: 7, defaults: defaults)
        var history: [ChatMessageItemAssociatedData] = []
        let token = preference.changes.start(next: { history.append(data($0)) })
        defer { token.dispose() }
        preference.setEnabled(true)
        preference.setEnabled(true)
        preference.setEnabled(false)
        XCTAssertEqual(history, [data(false), data(true), data(false)])
        XCTAssertNotEqual(data(false), data(true))
        XCTAssertNotEqual(data(nil), data(false))
        XCTAssertNotEqual(data(nil), data(true))

        // Layout can complete after the user has switched OFF again.
        let timestamp = try self.localTime(hour: 12)
        let times = history.map { transaction in
            messageStatusTimeText(timestamp: timestamp, dateTimeFormat: PresentationDateTimeFormat(), fullDate: false, captured: transaction.compactMessageSeconds, fallback: preference.current)
        }
        XCTAssertEqual(times, ["12:04\u{00a0}PM", "12:04:07\u{00a0}PM", "12:04\u{00a0}PM"])
    }
}
