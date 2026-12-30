import UIKit
import XCTest
import ComponentFlow
import HorizontalTabsComponent
import LiquidLens
import TelegramPresentationData

final class JerkgramFolderSelectionTests: XCTestCase {
    func testFolderSelectionMovesBothMasksAndKeepsActionsOnReuse() throws {
        let host = ComponentView<Empty>()
        var actions: [Int] = []
        let tabs = ["All", "Unread", "Work"].enumerated().map { index, text in
            HorizontalTabsComponent.Tab(
                id: AnyHashable(index),
                content: .title(.init(text: text, entities: [], enableAnimations: false)),
                badge: nil,
                action: { actions.append(index) }
            )
        }
        func select(_ index: Int, width: CGFloat, lift: Bool) throws -> CGRect {
            let size = host.update(
                transition: .immediate,
                component: AnyComponent(HorizontalTabsComponent(
                    context: nil, theme: defaultDarkPresentationTheme, tabs: tabs,
                    selectedTab: AnyHashable(index), isEditing: false,
                    liftWhileSwitching: lift, usesRoundedSelection: true
                )),
                environment: {},
                containerSize: CGSize(width: width, height: 44.0)
            )
            let view = try XCTUnwrap(host.view as? HorizontalTabsComponent.View)
            view.frame = CGRect(origin: .zero, size: size)
            let lenses = view.subviews.compactMap { $0 as? LiquidLensView }
            XCTAssertEqual(lenses.count, 1)
            let lens = try XCTUnwrap(lenses.first)
            let mask = try XCTUnwrap(lens.selectedContentView.mask as? UIImageView)
            let cutout = try XCTUnwrap(lens.contentView.mask?.subviews.first as? UIImageView)
            XCTAssertNotNil(mask.image)
            XCTAssertNotNil(cutout.image)
            XCTAssertFalse(mask.frame.isEmpty)
            XCTAssertEqual(mask.frame, cutout.frame)
            let buttons = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
            XCTAssertEqual(buttons.map { $0.accessibilityLabel }, ["All", "Unread", "Work"])
            XCTAssertEqual(buttons.indices.filter { buttons[$0].accessibilityTraits.contains(.selected) }, [index])
            if index == 0 {
                let last = try XCTUnwrap(buttons.last)
                XCTAssertTrue(last.accessibilityActivate())
            }
            return mask.frame
        }
        for (width, lift) in [(CGFloat(370.0), true), (CGFloat(768.0), false)] {
            let first = try select(0, width: width, lift: lift)
            let last = try select(XCTUnwrap(actions.last), width: width, lift: lift)
            XCTAssertGreaterThan(last.midX, first.midX)
            XCTAssertEqual(try select(0, width: width, lift: lift), first)
        }
        XCTAssertEqual(actions, [2, 2, 2, 2])
    }

    func testUnrelatedTabsKeepTheirDefaultSelection() {
        let normal = LiquidLensView(kind: .noContainer)
        let rounded = LiquidLensView(kind: .noContainer, usesRoundedSelection: true)
        XCTAssertNotNil(rounded.selectedContentView.mask)
        if #available(iOS 26.0, *) {
            XCTAssertNil(normal.selectedContentView.mask)
        } else {
            XCTAssertNotNil(normal.selectedContentView.mask)
        }
    }
}
