import UIKit
import XCTest
@testable import ItemListUI

final class ItemListSwitchConfirmationTests: XCTestCase {
    @MainActor
    func testReadbackRepairsOptimisticControlWithoutAnotherValueChange() throws {
        let node = ItemListSwitchItemNode(type: .regular)
        let control = try XCTUnwrap(node.contextSourceView as? UISwitch)
        var sends = 0
        let action = UIAction { _ in sends += 1 }
        control.addAction(action, for: .valueChanged)
        defer { control.removeAction(action, for: .valueChanged) }

        for stored in [true, false] {
            node.applySwitchValue(stored, animated: false)
            XCTAssertEqual(node.switchIsOn, stored)
            XCTAssertEqual(control.isOn, stored)
            control.setOn(!stored, animated: false)
            control.sendActions(for: .valueChanged)
            XCTAssertEqual(node.switchIsOn, !stored)
            node.applySwitchValue(stored, animated: true)
            XCTAssertEqual(node.switchIsOn, stored)
            XCTAssertEqual(control.isOn, stored)
        }
        XCTAssertEqual(sends, 2)
    }

    @MainActor
    func testRepeatedIntentRefusalAndSynchronousReplacement() {
        let node = ItemListSwitchItemNode(type: .regular)
        var stored = false
        var attempts = 0
        for _ in 0 ..< 2 {
            node.submitConfirmed(true, read: { stored }, update: {
                stored = $0
                attempts += 1
            }, isCurrent: { true })
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(node.switchIsOn)
        node.applySwitchValue(false, animated: false)
        node.submitConfirmed(false, read: { stored }, update: { _ in attempts += 1 }, isCurrent: { true })
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(node.switchIsOn)
        node.submitConfirmed(false, read: { stored }, update: { _ in
            node.applySwitchValue(false, animated: false)
        }, isCurrent: { false })
        XCTAssertFalse(node.switchIsOn)
    }
}
