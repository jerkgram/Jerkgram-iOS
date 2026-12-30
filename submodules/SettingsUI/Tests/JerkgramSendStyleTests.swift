import Foundation
import UIKit
import XCTest
import TelegramCore
import TextFormat
@testable import SettingsUI

final class JerkgramSendStyleTests: XCTestCase {
    func testDisclosureKeepsReadableChoiceEvenForSpoilers() {
        for style in JerkgramSendStyle.allCases {
            let text = JerkgramSendStyle.title(raw: style.rawValue, language: "en")
            let detail = style.detailLabel(text, color: .blue)
            XCTAssertEqual(detail.string, text)
            let attributes = detail.attributes(at: 0, effectiveRange: nil)
            XCTAssertEqual((attributes[.font] as? UIFont)?.pointSize, 15)
            XCTAssertEqual(attributes[.foregroundColor] as? UIColor, UIColor.blue)
            XCTAssertEqual(attributes[.underlineStyle] != nil, style == .underline)
            XCTAssertEqual(attributes[.strikethroughStyle] != nil, style == .strikethrough)
        }
    }

    func testChoiceTypographyKeepsLocalizedLabelAndFontSize() throws {
        for style in JerkgramSendStyle.allCases {
            let text = JerkgramSendStyle.title(raw: style.rawValue, language: "ru")
            let title = style.styledTitle(text, size: 23, color: .blue)
            XCTAssertEqual(title.string, text)
            let attributes = title.attributes(at: 0, effectiveRange: nil)
            XCTAssertEqual((attributes[.font] as? UIFont)?.pointSize, 23)
            XCTAssertEqual(attributes[.underlineStyle] != nil, style == .underline)
            XCTAssertEqual(attributes[.strikethroughStyle] != nil, style == .strikethrough)
        }
    }

    func testNativeStylesKeepExistingEntitiesAndUseEachPiecesUTF16Length() {
        let manual = MessageTextEntity(range: 0 ..< 1, type: .Italic)
        let styles: [(JerkgramSendStyle, MessageTextEntityType)] = [
            (.bold, .Bold), (.italic, .Italic), (.monospace, .Code),
            (.strikethrough, .Strikethrough), (.underline, .Underline)
        ]
        for (style, type) in styles {
            for text in ["A😀e\u{301}", String(repeating: "я", count: 4096), "B🇮🇹"] {
                let expected = [manual, MessageTextEntity(range: 0 ..< text.utf16.count, type: type)]
                let result = style.applying(to: text, entities: [manual])
                XCTAssertEqual(result, expected)
                XCTAssertEqual(style.applying(to: text, entities: result), expected)
            }
        }
        for style in JerkgramSendStyle.allCases {
            XCTAssertTrue(style.applying(to: "", entities: []).isEmpty)
        }
        XCTAssertEqual(JerkgramSendStyle.normal.applying(to: "X", entities: [manual]), [manual])
    }

    func testWordsAndOneSpanSampleHaveDistinctRanges() {
        let text = "😀Я2, hi\n漢字!"
        let style = JerkgramSendStyle.spoiler
        let expected = [2 ..< 4, 6 ..< 8, 9 ..< 11].map { MessageTextEntity(range: $0, type: .Spoiler) }
        XCTAssertEqual(style.applying(to: text, entities: []), expected)
        XCTAssertEqual(style.applying(to: text, entities: [expected[0]]), expected)
        XCTAssertTrue(style.applying(to: "😀 — !", entities: []).isEmpty)
        XCTAssertEqual(style.sample(prefix: "🎵 ", body: text), [MessageTextEntity(range: 3 ..< 15, type: .Spoiler)])
        XCTAssertTrue(JerkgramSendStyle.normal.sample(prefix: "🎵 ", body: text).isEmpty)
    }

    func testPartialSpoilersKeepManualRangesAndFillOnlyGaps() {
        let text = "😀abcde fg hij"
        let authored = [
            MessageTextEntity(range: 9 ..< 12, type: .Spoiler),
            MessageTextEntity(range: 3 ..< 4, type: .Spoiler),
            MessageTextEntity(range: 5 ..< 9, type: .Spoiler),
            MessageTextEntity(range: 6 ..< 8, type: .Spoiler),
            MessageTextEntity(range: 0 ..< 14, type: .Bold)
        ]
        let result = JerkgramSendStyle.spoiler.applying(to: text, entities: authored)
        XCTAssertEqual(result, authored + [2 ..< 3, 4 ..< 5, 12 ..< 14].map {
            MessageTextEntity(range: $0, type: .Spoiler)
        })
        XCTAssertEqual(JerkgramSendStyle.spoiler.applying(to: text, entities: result), result)
    }

    func testWholeClustersKeepOriginalUTF16AndEmojiBoundaries() {
        let style = JerkgramSendStyle.spoiler
        for word in ["é", "e\u{301}", "कि", "𝟙", "a\u{301}बि3"] {
            let end = 2 + word.utf16.count
            let actual = style.applying(to: "😀" + word + "👍🏻", entities: [])
            XCTAssertEqual(actual, [MessageTextEntity(range: 2 ..< end, type: .Spoiler)])
        }
        XCTAssertTrue(style.applying(to: "1️⃣ 👨‍👩‍👧‍👧 🇮🇹", entities: []).isEmpty)
        let manual = MessageTextEntity(range: 2 ..< 4, type: .Spoiler)
        let result = style.applying(to: "e\u{301}कि!", entities: [manual])
        XCTAssertEqual(result, [manual, MessageTextEntity(range: 0 ..< 2, type: .Spoiler)])
    }

    func testNativeSplitBeforeComposedLetterOrSurrogate() {
        let punctuation = ".\u{301}" + String(repeating: "x", count: 4095)
        let split = breakChatInputText(NSAttributedString(string: punctuation))
        XCTAssertEqual(split.map(\.length), [4096, 1])
        XCTAssertEqual(split.map(\.string).joined(), punctuation)
        let prefix = String(repeating: "a", count: 4095)
        for cluster in ["e\u{301}", "कि", "𝟙", "👩‍💻"] {
            let pieces = breakChatInputText(NSAttributedString(string: prefix + cluster + "z"))
            XCTAssertEqual(pieces.map(\.string), [prefix, cluster + "z"])
            guard pieces.count == 2 else { continue }
            let entities = JerkgramSendStyle.spoiler.applying(to: pieces[1].string, entities: [])
            let start = cluster == "👩‍💻" ? cluster.utf16.count : 0
            XCTAssertEqual(entities, [MessageTextEntity(range: start ..< pieces[1].length, type: .Spoiler)])
        }
    }

    func testMultiwordManualSpoilersAreNotDuplicated() {
        let text = "one two three four"
        let authored = [
            MessageTextEntity(range: 4 ..< 7, type: .Spoiler),
            MessageTextEntity(range: 0 ..< 13, type: .Spoiler),
            MessageTextEntity(range: 0 ..< 3, type: .Bold)
        ]
        let result = JerkgramSendStyle.spoiler.applying(to: text, entities: authored)
        XCTAssertEqual(result, authored + [MessageTextEntity(range: 14 ..< 18, type: .Spoiler)])
        XCTAssertEqual(JerkgramSendStyle.spoiler.applying(to: text, entities: result), result)
        let whole = [MessageTextEntity(range: 0 ..< text.utf16.count, type: .Spoiler)]
        XCTAssertEqual(JerkgramSendStyle.spoiler.applying(to: text, entities: whole), whole)
    }

    func testScopedValuesAndUnknownStringsSurviveOpeningThePage() throws {
        let suite = "SendStyleTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "jerkgram.account.42.setting.jerkgram.Messages.SendTextStyle"
        defaults.set("italic", forKey: "jerkgram.Messages.SendTextStyle")
        defaults.set("future", forKey: key)
        let preference = JerkgramSendStylePreference(accountPeerId: 42, defaults: defaults)
        XCTAssertEqual(JerkgramSendStylePreference.read(accountPeerId: 42, defaults: defaults), "future")
        XCTAssertNil(JerkgramSendStyle(rawValue: "future"))
        XCTAssertEqual(JerkgramSendStyle.title(raw: "future", language: "ru-RU"), "Обычный")
        XCTAssertEqual(JerkgramSendStyle.title(raw: "spoiler", language: "de"), "Spoiler")
        XCTAssertEqual(defaults.string(forKey: key), "future")
        XCTAssertEqual(JerkgramSendStylePreference.read(accountPeerId: 43, defaults: defaults), "normal")
        var events: [String] = []
        let token = preference.changes.start(next: { raw in
            XCTAssertEqual(preference.current, JerkgramSendStyle(rawValue: raw) ?? .normal)
            events.append(raw)
        })
        defer { token.dispose() }
        XCTAssertEqual(preference.current, .normal)
        preference.select(.bold)
        preference.select(.bold)
        XCTAssertEqual(events, ["future", "bold"])
        XCTAssertEqual(preference.current, .bold)
        XCTAssertEqual(defaults.string(forKey: key), "bold")
        XCTAssertEqual(defaults.string(forKey: "jerkgram.Messages.SendTextStyle"), "italic")
        defaults.set(1, forKey: key)
        preference.refresh()
        XCTAssertEqual(events, ["future", "bold", "normal"])
        XCTAssertEqual(preference.current, .normal)
        XCTAssertEqual(JerkgramSendStylePreference.read(accountPeerId: 42, defaults: defaults), "normal")
    }
}
