import Foundation

/// Experimental comparator retained only for regression and cost controls.
/// Application edits no longer construct or consume this observation.
struct ComposerInputEcho<Value: Equatable> {
    struct Rendering: Equatable {
        let theme: ObjectIdentifier
        let fontSize: CGFloat
        let spoilersRevealed: Bool
        let fullTranslucency: Bool
        let availableEmojis: Set<String>
    }

    private let editor: ObjectIdentifier
    private let value: Value
    private let selection: NSRange
    private let rendering: Rendering
    private let display: NSAttributedString

    init(editor: AnyObject, value: Value, selection: NSRange, rendering: Rendering, display: NSAttributedString) {
        self.editor = ObjectIdentifier(editor)
        self.value = value
        self.selection = selection
        self.rendering = rendering
        // NSTextStorage can mutate during callbacks. Immutable strings may share their backing.
        self.display = display.copy() as! NSAttributedString
    }

    static func take(_ pending: inout Self?) -> Self? {
        defer { pending = nil }
        return pending
    }

    func matches(editor: AnyObject, value: Value, selection: NSRange, rendering: Rendering,
                 marked: Bool, liveSelection: NSRange, liveText: String, display: NSAttributedString,
                 literal: @autoclosure () -> String, liveValue: @autoclosure () -> Value) -> Bool {
        guard !marked, self.editor == ObjectIdentifier(editor), self.selection == selection,
              selection == liveSelection, self.rendering == rendering, self.value == value else {
            return false
        }
        // Canonically equivalent strings can have different UTF-16 offsets.
        return self.display.string.utf16.elementsEqual(liveText.utf16)
            && liveText.utf16.elementsEqual(literal().utf16)
            && self.display.isEqual(to: display)
            && liveValue() == value
    }
}
