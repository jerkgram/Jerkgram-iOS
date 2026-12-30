import XCTest
import TelegramCore
import SwiftSignalKit
@testable import TextProcessingScreen

final class TextProcessingTranslationTests: XCTestCase {
    func testLanguageSampleKeepsWholeGraphemesAndOriginalCodeUnits() {
        let prefix = String(repeating: "я", count: 255)
        for last in ["👩🏽‍💻", "е\u{301}", "🇧🇷"] {
            let input = prefix + last + "omitted"
            let sample = textProcessingLanguageSample(input)
            XCTAssertEqual(Array(sample.utf16), Array((prefix + last).utf16))
        }
        XCTAssertEqual(textProcessingLanguageSample(""), "")
        XCTAssertEqual(textProcessingLanguageSample("Привет!"), "Привет!")
    }

    func testOnlyLatestRequestCanPublishEvenWhenReturningToSameLanguage() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        let first = state.replaceRequest()
        XCTAssertTrue(state.accepts(first))
        let second = state.replaceRequest()
        let third = state.replaceRequest()
        XCTAssertFalse(state.accepts(first))
        XCTAssertFalse(state.accepts(second))
        XCTAssertTrue(state.accepts(third))
        XCTAssertFalse(TextProcessingTranslateContentComponent.ExternalState().accepts(third))
    }

    func testLeavingAnUnfinishedTranslationRetainsTheRequestedLanguage() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        state.prepareTranslation(language: "uk")
        let outgoing = state.replaceRequest()
        XCTAssertTrue(state.isProcessing)
        state.leaveTranslation()
        XCTAssertFalse(state.accepts(outgoing))
        XCTAssertFalse(state.isProcessing)
        XCTAssertNil(state.result)
        XCTAssertEqual(state.initialLanguage, "uk")
        state.prepareTranslation(language: "uk")
        let incoming = state.replaceRequest()
        XCTAssertTrue(state.accepts(incoming))
        XCTAssertFalse(state.accepts(outgoing))
    }

    func testLeavingIdleTabDoesNotReinitializeItsResult() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        state.prepareTranslation(language: "es")
        state.leaveTranslation()
        XCTAssertEqual(state.result?.language, "es")
        XCTAssertFalse(state.isProcessing)
    }

    func testErrorStopsLoadingAndOnlyAnExplicitRetryCanPublish() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        state.prepareTranslation(language: "ru")
        let first = state.replaceRequest()
        XCTAssertTrue(state.finishTranslation(first, language: "ru", text: nil))
        XCTAssertFalse(state.isProcessing)
        XCTAssertTrue(state.canRetryTranslation)
        XCTAssertNil(state.copyableTranslation)
        state.leaveTranslation()
        XCTAssertEqual(state.result?.language, "ru")
        XCTAssertTrue(state.canRetryTranslation)

        let retry = state.replaceRequest()
        XCTAssertFalse(state.canRetryTranslation)
        XCTAssertFalse(state.finishTranslation(first, language: "ru", text: .plain(text: "late", entities: [])))
        XCTAssertFalse(state.finishTranslation(retry, language: "uk", text: nil))
        XCTAssertTrue(state.isProcessing)
        let text = ComposedRichMessage.plain(text: "повтор 👩🏽‍💻", entities: [])
        XCTAssertTrue(state.finishTranslation(retry, language: "ru", text: text))
        XCTAssertFalse(state.finishTranslation(retry, language: "ru", text: nil))
        XCTAssertEqual(state.copyableTranslation, text)
        state.leaveTranslation()
        XCTAssertEqual(state.copyableTranslation, text)
        XCTAssertFalse(state.canRetryTranslation)
    }

    func testLanguageReplacementAndLeaveRevokeOwnershipBeforeDisposal() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        state.prepareTranslation(language: "ru")
        let first = state.replaceRequest()
        var disposed = 0
        first.set(ActionDisposable { [weak first] in
            disposed += 1
            if let first {
                XCTAssertFalse(state.finishTranslation(first, language: "ru", text: .plain(text: "old", entities: [])))
            }
        })
        state.prepareTranslation(language: "en")
        let second = state.replaceRequest()
        second.set(ActionDisposable { disposed += 1 })
        XCTAssertEqual(disposed, 1)
        state.leaveTranslation()
        XCTAssertEqual(disposed, 2)
        XCTAssertFalse(state.finishTranslation(second, language: "en", text: nil))
        XCTAssertFalse(state.canRetryTranslation)
        XCTAssertNil(state.copyableTranslation)
        XCTAssertEqual(state.initialLanguage, "en")
    }

    func testEmptyOutputNeverBecomesCopyableOrLeavesTheSpinnerActive() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        for value in [ComposedRichMessage.empty, .plain(text: " \n\t", entities: [])] {
            state.prepareTranslation(language: "en")
            let request = state.replaceRequest()
            XCTAssertTrue(state.finishTranslation(request, language: "en", text: value))
            XCTAssertNil(state.copyableTranslation)
            XCTAssertTrue(state.canRetryTranslation)
            XCTAssertFalse(state.isProcessing)
        }
    }

    func testAReentrantResultObserverCannotStopTheReplacementRequest() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        var second: MetaDisposable?
        state.prepareTranslation(language: "de")
        let first = state.replaceRequest()
        state.resultUpdated = { [weak state] result in
            guard let state, result?.text != nil else { return }
            XCTAssertNil(state.copyableTranslation)
            state.prepareTranslation(language: "fr")
            second = state.replaceRequest()
        }
        XCTAssertTrue(state.finishTranslation(first, language: "de", text: .plain(text: "alt", entities: [])))
        XCTAssertTrue(state.isProcessing)
        XCTAssertEqual(state.result?.language, "fr")
        XCTAssertNil(state.copyableTranslation)
        XCTAssertNotNil(second)
        state.leaveTranslation()
    }

    func testSheetRevokesCopyApplyAndDelayedSendTogether() {
        let state = TextProcessingTranslateContentComponent.ExternalState()
        let sheet = TextProcessingContentComponent.ExternalState()
        let first = ComposedRichMessage.plain(text: "first", entities: [])
        state.prepareTranslation(language: "en")
        let request = state.replaceRequest()
        XCTAssertTrue(state.finishTranslation(request, language: "en", text: first))
        sheet.updateTranslation(state)
        XCTAssertEqual(sheet.readyResult, first)
        state.prepareTranslation(language: "ru")
        sheet.updateTranslation(state)
        XCTAssertNil(sheet.readyResult)
        let retry = state.replaceRequest()
        sheet.updateTranslation(state)
        XCTAssertNil(sheet.readyResult)
        XCTAssertTrue(state.finishTranslation(retry, language: "ru", text: nil))
        sheet.updateTranslation(state)
        XCTAssertNil(sheet.readyResult)
        XCTAssertTrue(sheet.translationUnavailable)
        let final = state.replaceRequest()
        let second = ComposedRichMessage.plain(text: "второй", entities: [])
        XCTAssertTrue(state.finishTranslation(final, language: "ru", text: second))
        sheet.updateTranslation(state)
        XCTAssertEqual(sheet.readyResult, second)
        XCTAssertNotEqual(sheet.readyResult, first)
        sheet.updateTranslation(nil)
        XCTAssertFalse(sheet.translationUnavailable)
    }
}
