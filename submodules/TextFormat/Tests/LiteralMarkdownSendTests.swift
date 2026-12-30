import XCTest
import UIKit
import TelegramCore
@testable import TextFormat

final class LiteralMarkdownSendTests: XCTestCase {
    func testTypedDelimitersStayLiteral() throws {
        for value in ["******", "**жирный**", "__курсив__", "||скрыто||", "~~текст~~", "`код`", "```swift\nlet a = 1\n```"] {
            let input = NSAttributedString(string: value)
            let result = chatComposerTextMessages(effectiveInputText: input, parseMarkdown: false)
            XCTAssertEqual(result.pieces.count, 1)
            let piece = try XCTUnwrap(result.pieces.first)
            XCTAssertEqual(piece.text.string, value)
            XCTAssertTrue(piece.entities.isEmpty)
        }
    }

    func testStructuralMarkupAndMarkersStayLiteral() throws {
        for value in ["# Заголовок\n\n> Цитата\n\n- Пункт", "1. Один\n2. Два", "[ссылка](https://example.com)", "[🙂](tg://emoji?id=42)", "@123 (имя)", "````\n**текст**\n````"] {
            let result = chatComposerTextMessages(effectiveInputText: NSAttributedString(string: value), parseMarkdown: false)
            XCTAssertEqual(result.pieces.map { $0.text.string }.joined(), value)
        }
    }

    func testManualFormattingSurvivesLiteralMode() throws {
        let input = NSMutableAttributedString(string: "****** текст")
        input.addAttribute(ChatTextInputAttributes.bold, value: true as NSNumber, range: NSRange(location: 7, length: 5))
        let result = chatComposerTextMessages(effectiveInputText: input, parseMarkdown: false)
        let piece = try XCTUnwrap(result.pieces.first)
        XCTAssertEqual(piece.text.string, input.string)
        XCTAssertEqual(piece.entities, [MessageTextEntity(range: 7 ..< 12, type: .Bold)])
    }

    func testDefaultStillParsesMarkdown() throws {
        let input = NSAttributedString(string: "**текст**")
        let piece = try XCTUnwrap(chatComposerTextMessages(effectiveInputText: input).pieces.first)
        XCTAssertEqual(piece.text.string, "текст")
        XCTAssertEqual(piece.entities, [MessageTextEntity(range: 0 ..< 5, type: .Bold)])
    }

    func testNumericTextSurvivesBetweenMarkdownRuns() {
        for (input, expected) in [("@123 (имя)", "@123 (имя)"), ("**a** @123 (имя) __z__", "a @123 (имя) z")] {
            let result = chatComposerTextMessages(effectiveInputText: NSAttributedString(string: input))
            XCTAssertEqual(result.pieces.map { $0.text.string }.joined(), expected)
        }
    }

    func testEarlierManualStyleDoesNotReplaceNextMatch() {
        let input = NSMutableAttributedString(string: "**abc** __xyz__")
        input.addAttribute(ChatTextInputAttributes.underline, value: true as NSNumber, range: NSRange(location: 2, length: 3))
        let result = convertMarkdownToAttributes(input)
        XCTAssertEqual(result.string, "**abc** xyz")
        XCTAssertNotNil(result.attribute(ChatTextInputAttributes.underline, at: 2, effectiveRange: nil))
        XCTAssertNotNil(result.attribute(ChatTextInputAttributes.italic, at: 8, effectiveRange: nil))
    }

    func testManualStyleSurvivesAfterEmojiAndMarkdown() {
        for (suffix, word) in [("__текст__", "текст"), ("```swift\nlet x\n```", "let x"), ("@123 (имя)", "имя")] {
            let input = NSMutableAttributedString(string: "**🙂** и " + suffix)
            let range = (input.string as NSString).range(of: word)
            input.addAttribute(ChatTextInputAttributes.underline, value: true as NSNumber, range: range)
            let result = convertMarkdownToAttributes(input)
            let expected = "🙂 и " + suffix
            XCTAssertEqual(result.string, expected)
            var actual: [NSRange] = []
            result.enumerateAttribute(ChatTextInputAttributes.underline, in: NSRange(location: 0, length: result.length)) { value, range, _ in
                if value != nil { actual.append(range) }
            }
            XCTAssertEqual(actual, [(expected as NSString).range(of: word)])
            XCTAssertTrue(convertMarkdownToAttributes(input, enabled: false).isEqual(to: input))
        }
    }

    func testManualFormattingAroundMarkdown() {
        XCTAssertEqual(convertMarkdownToAttributes(NSAttributedString(string: "**a**!__b__ **c**")).string, "a!b c")
        XCTAssertEqual(convertMarkdownToAttributes(NSAttributedString(string: "text**a** and pre__b__")).string, "text**a** and pre__b__")
        let input = NSMutableAttributedString(string: "x __abc__!")
        input.addAttribute(ChatTextInputAttributes.underline, value: true as NSNumber, range: NSRange(location: 1, length: 1))
        input.addAttribute(ChatTextInputAttributes.bold, value: true as NSNumber, range: NSRange(location: 9, length: 1))
        let result = convertMarkdownToAttributes(input)
        XCTAssertEqual(result.string, "x abc!")
        XCTAssertNotNil(result.attribute(ChatTextInputAttributes.underline, at: 1, effectiveRange: nil))
        XCTAssertNotNil(result.attribute(ChatTextInputAttributes.bold, at: 5, effectiveRange: nil))
        XCTAssertNil(result.attribute(ChatTextInputAttributes.italic, at: 1, effectiveRange: nil))
        XCTAssertNotNil(result.attribute(ChatTextInputAttributes.italic, at: 2, effectiveRange: nil))
        XCTAssertNil(result.attribute(ChatTextInputAttributes.italic, at: 5, effectiveRange: nil))

        let delimiter = NSMutableAttributedString(string: "**abc**")
        delimiter.addAttribute(ChatTextInputAttributes.underline, value: true as NSNumber, range: NSRange(location: 0, length: 2))
        XCTAssertTrue(convertMarkdownToAttributes(delimiter).isEqual(to: delimiter))
        XCTAssertEqual(convertMarkdownToAttributes(NSAttributedString(string: "x ```code```\nend")).string, "x code\nend")
    }

    func testPastedFencesKeepInteriorLineEndings() {
        for language in ["swift", ""] {
            let input = NSAttributedString(string: "x ```\(language)\r\nabc\r\ndef\r\n```\r\nend")
            let result = convertMarkdownToAttributes(input)
            XCTAssertEqual(result.string, "x abc\r\ndef\r\nend")
            var range = NSRange()
            let block = result.attribute(ChatTextInputAttributes.block, at: 2, effectiveRange: &range) as? ChatTextInputTextQuoteAttribute
            XCTAssertEqual(block?.kind, .code(language: language.isEmpty ? nil : language))
            XCTAssertEqual(range, NSRange(location: 2, length: 8))
            XCTAssertTrue(convertMarkdownToAttributes(input, enabled: false).isEqual(to: input))
        }
    }

    func testShortBacktickRunsAreKept() {
        for length in 4 ... 6 {
            let input = NSAttributedString(string: String(repeating: "`", count: length))
            XCTAssertEqual(convertMarkdownToAttributes(input).string, input.string)
        }
    }
}
