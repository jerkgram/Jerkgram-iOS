import Foundation
import XCTest
import AccountContext
@testable import ChatTextInputPanelNode

final class ComposerTranslationSelectionTests: XCTestCase {
    private func state(_ text: String, _ selection: Range<Int>) -> ChatTextInputState {
        return ChatTextInputState(inputText: NSAttributedString(string: text), selectionRange: selection)
    }

    func testKeepsSurroundingUTF16AndRejectsChangedSelection() throws {
        let prefix = "👩🏽‍💻 "
        let draft = prefix + "hello 🏠"
        let range = prefix.utf16.count ..< (prefix.utf16.count + 5)
        let input = self.state(draft, range)
        let selection = try XCTUnwrap(ComposerTranslationSelection(input))
        XCTAssertEqual(selection.text.string, "hello")
        let answer = NSAttributedString(string: "привет")
        XCTAssertEqual(selection.applying(answer, to: input)?.inputText.string, prefix + "привет 🏠")
        XCTAssertNil(selection.applying(answer, to: self.state(draft, 0 ..< 0)))
        XCTAssertNil(selection.applying(answer, to: self.state(draft + "!", range)))
        XCTAssertNil(selection.applying(NSAttributedString(string: ""), to: input))
        XCTAssertNil(ComposerTranslationSelection(self.state(draft, 0 ..< 0)))
    }

    func testCanonicallyEquivalentButDifferentDraftIsNotReplaced() throws {
        let input = self.state("x é", 0 ..< 1)
        let selection = try XCTUnwrap(ComposerTranslationSelection(input))
        let edited = self.state("x e\u{301}", 0 ..< 1)
        XCTAssertNil(selection.applying(NSAttributedString(string: "y"), to: edited))
    }
}
