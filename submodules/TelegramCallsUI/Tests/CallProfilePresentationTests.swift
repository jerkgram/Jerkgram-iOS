import UIKit
import XCTest
@testable import TelegramCallsUI

final class CallProfilePresentationTests: XCTestCase {
    @MainActor
    func testDismissalAndForegroundChangesDoNotWakeAnOffWindowBackdrop() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow)
        let container = PrivateCallContainerView()
        defer { container.removeFromSuperview() }
        var events: [Bool] = []
        container.onBackdropVisibilityChanged = { events.append($0) }

        container.applicationInForeground = true
        XCTAssertTrue(events.isEmpty)
        window.addSubview(container)
        container.applicationInForeground = true
        XCTAssertEqual(events, [true])
        container.removeFromSuperview()
        container.applicationInForeground = false
        container.applicationInForeground = true
        XCTAssertEqual(events, [true, false])

        window.addSubview(container)
        container.applicationInForeground = false
        container.applicationInForeground = false
        container.applicationInForeground = true
        container.removeFromSuperview()
        XCTAssertEqual(events, [true, false, true, false, true, false])
    }

    @MainActor
    func testConferenceHandoffDoesNotReattachPrivateBackdrop() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow)
        let container = PrivateCallContainerView()
        defer { container.removeFromSuperview() }
        var events: [Bool] = []
        container.onBackdropVisibilityChanged = { events.append($0) }
        window.addSubview(container)
        XCTAssertTrue(events.isEmpty)
        container.applicationInForeground = true
        container.onBackdropVisibilityChanged = nil
        container.removeFromSuperview()
        window.addSubview(container)
        container.applicationInForeground = false
        container.applicationInForeground = true
        XCTAssertEqual(events, [true])
    }
}
