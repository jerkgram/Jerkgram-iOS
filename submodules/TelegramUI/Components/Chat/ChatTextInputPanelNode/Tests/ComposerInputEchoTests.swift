import Foundation
import XCTest

final class ComposerInputEchoTests: XCTestCase {
    private typealias Echo = ComposerInputEcho<Int>
    private let editor = NSObject()
    private let theme = NSObject()
    private let selection = NSRange(location: 1, length: 0)

    private func rendering(_ spoilers: Bool = false) -> Echo.Rendering {
        return Echo.Rendering(theme: ObjectIdentifier(self.theme), fontSize: 17, spoilersRevealed: spoilers, fullTranslucency: true, availableEmojis: ["⭐️"])
    }

    private func observation(_ display: NSAttributedString = NSAttributedString(string: "é")) -> Echo {
        return Echo(editor: self.editor, value: 1, selection: self.selection, rendering: self.rendering(), display: display)
    }

    private func matches(_ echo: Echo, editor: NSObject? = nil, value: Int = 1, marked: Bool = false,
                         selection: NSRange? = nil, liveSelection: NSRange? = nil, spoilers: Bool = false,
                         literal: String = "é", display: NSAttributedString = NSAttributedString(string: "é"),
                         liveValue: Int = 1) -> Bool {
        return echo.matches(editor: editor ?? self.editor, value: value, selection: selection ?? self.selection,
                            rendering: self.rendering(spoilers), marked: marked, liveSelection: liveSelection ?? self.selection,
                            liveText: display.string, display: display, literal: literal, liveValue: liveValue)
    }

    func testComparisonCostOnlyAfterLiteralAndMarkedChecks() {
        let display = NSAttributedString(string: "é")
        let echo = self.observation(display)
        var literalReads = 0
        var modelReads = 0
        func literal(_ value: String) -> String {
            literalReads += 1
            return value
        }
        func model() -> Int {
            modelReads += 1
            return 1
        }
        func attempt(_ value: String, marked: Bool) -> Bool {
            return echo.matches(editor: self.editor, value: 1, selection: self.selection, rendering: self.rendering(),
                                marked: marked, liveSelection: self.selection, liveText: display.string, display: display,
                                literal: literal(value), liveValue: model())
        }
        XCTAssertFalse(attempt("é", marked: true))
        XCTAssertEqual(literalReads, 0)
        XCTAssertFalse(attempt("e\u{301}", marked: false))
        XCTAssertEqual(literalReads, 1)
        XCTAssertEqual(modelReads, 0)
        XCTAssertTrue(attempt("é", marked: false))
        XCTAssertEqual(literalReads, 2)
        XCTAssertEqual(modelReads, 1)
    }

    func testConsumedOnceEvenOnMismatch() throws {
        var pending: Echo? = self.observation()
        let first = try XCTUnwrap(Echo.take(&pending))
        XCTAssertNil(Echo.take(&pending))
        XCTAssertTrue(self.matches(first))
        pending = self.observation()
        let stale = try XCTUnwrap(Echo.take(&pending))
        XCTAssertFalse(self.matches(stale, editor: NSObject()))
        XCTAssertNil(Echo.take(&pending))
    }

    func testMarkedSelectionSemanticAndRenderingChangesFallBack() {
        let echo = self.observation()
        XCTAssertFalse(self.matches(echo, marked: true))
        XCTAssertFalse(self.matches(echo, selection: NSRange(location: 0, length: 0)))
        XCTAssertFalse(self.matches(echo, liveSelection: NSRange(location: 0, length: 1)))
        XCTAssertFalse(self.matches(echo, value: 2))
        XCTAssertFalse(self.matches(echo, liveValue: 2))
        XCTAssertFalse(self.matches(echo, spoilers: true))
    }

    func testCanonicalEquivalenceCannotNormalizeTheDraftSilently() {
        let echo = self.observation()
        XCTAssertEqual("é", "e\u{301}")
        XCTAssertFalse(self.matches(echo, literal: "e\u{301}"))
        XCTAssertFalse(self.matches(echo, literal: "e\u{301}", display: NSAttributedString(string: "e\u{301}")))
    }

    func testReentrantFormattingMutationUsesOriginalDisplayValue() {
        let display = NSMutableAttributedString(string: "é")
        let echo = self.observation(display)
        display.addAttribute(NSAttributedString.Key("test"), value: 1, range: NSRange(location: 0, length: 1))
        XCTAssertFalse(self.matches(echo, display: display))
    }
}
