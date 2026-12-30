import XCTest
@testable import SettingsUI

final class JerkgramSettingsPageTests: XCTestCase {
    func testOrdinaryRootPagesKeepTheirIDsAcrossLanguages() {
        let pages = JerkgramSettingsPage.visible(isBotAccount: false)
        XCTAssertEqual(pages.map(\.rawValue), [0, 1, 2, 3, 4, 5, 7])
        XCTAssertEqual(pages.map(\.name), ["home", "ghostMode", "messages", "protectedContent", "mediaStories", "appearance", "about"])
        XCTAssertEqual(pages.map { $0.title(language: "RU_ru") }, ["Jerkgram", "Режим призрака", "Сообщения", "Защищённый контент", "Медиа и истории", "Интерфейс", "О Jerkgram"])
        XCTAssertEqual(pages.map { $0.title(language: "de") }, ["Jerkgram", "Ghost Mode", "Messages", "Protected Content", "Media & Stories", "Interface", "About"])
        XCTAssertEqual(JerkgramSettingsPage.visible(isBotAccount: true).map(\.rawValue), [0, 2, 3, 4, 5, 7])
        XCTAssertEqual(JerkgramSettingsStrings(language: "ru-RU").support, "Поддержать проект")
        XCTAssertEqual(JerkgramSettingsStrings(language: "en").support, "Support the Project")
    }

    func testReentryRequiresSamePageRootAndLiveAccountContext() {
        var root: NSObject? = NSObject()
        var account: NSObject? = NSObject()
        let route = JerkgramSettingsRoute(root: root!, account: account!, page: .messages)
        XCTAssertTrue(route.matches(root: root!, account: account!, page: .messages))
        XCTAssertFalse(route.matches(root: root!, account: account!, page: .appearance))
        XCTAssertFalse(route.matches(root: NSObject(), account: account!, page: .messages))
        XCTAssertFalse(route.matches(root: root!, account: NSObject(), page: .messages))
        root = nil
        account = nil
        XCTAssertNil(route.root)
        XCTAssertNil(route.account)
    }
}
