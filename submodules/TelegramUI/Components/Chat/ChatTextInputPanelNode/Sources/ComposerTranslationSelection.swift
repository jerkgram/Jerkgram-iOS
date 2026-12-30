import Foundation
import AccountContext

/// Captured only for a user-initiated translation. A sheet returning after
/// selection loss must never turn a range edit into whole-draft replacement.
struct ComposerTranslationSelection {
    private let original: ChatTextInputState
    private let literal: String
    private let range: NSRange
    let text: NSAttributedString

    init?(_ state: ChatTextInputState) {
        let selection = state.selectionRange
        guard !selection.isEmpty else { return nil }
        let input = state.inputText
        let range = NSRange(location: selection.lowerBound, length: selection.count)
        guard Range(range, in: input.string) != nil else { return nil }
        self.original = state
        self.literal = input.string
        self.range = range
        self.text = input.attributedSubstring(from: range)
    }

    func applying(_ translation: NSAttributedString, to current: ChatTextInputState) -> ChatTextInputState? {
        guard translation.length != 0, current == self.original,
              self.literal.utf16.elementsEqual(current.inputText.string.utf16) else { return nil }
        return current.replacingFlatRange(self.range, with: translation)
    }
}
