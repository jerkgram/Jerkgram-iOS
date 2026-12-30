import UIKit
import ChatInputTextNode
import Display
import TelegramPresentationData
import TextFormat

enum JerkgramFormatCommand: String, CaseIterable {
    case lineBreak, clear, quote, spoiler, bold, italic, monospace, link, underline, strikethrough, code, pullQuote

    var nativeAction: ChatRichTextFormatAction? {
        switch self {
        case .lineBreak, .link: return nil
        case .clear: return .clearFormatting
        case .bold: return .bold
        case .italic: return .italic
        case .underline: return .underline
        case .strikethrough: return .strikethrough
        case .monospace: return .monospace
        case .spoiler: return .spoiler
        case .quote: return .quote
        case .code: return .code
        case .pullQuote: return .pullQuote
        }
    }

    var typingAttribute: NSAttributedString.Key? {
        switch self {
        case .bold: return ChatTextInputAttributes.bold
        case .italic: return ChatTextInputAttributes.italic
        case .underline: return ChatTextInputAttributes.underline
        case .strikethrough: return ChatTextInputAttributes.strikethrough
        case .monospace: return ChatTextInputAttributes.monospace
        case .spoiler: return ChatTextInputAttributes.spoiler
        default: return nil
        }
    }

    static let inlineAttributes = Self.allCases.compactMap(\.typingAttribute)

    // Like the native editor's clearInlineFormatting, leave the document structure
    // and entities (especially mentions, dates and custom emoji) intact.
    static func clearingStyles(_ text: NSAttributedString, range: NSRange) -> NSAttributedString {
        guard range.length > 0, range.location >= 0, range.location <= text.length - range.length else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        for key in Self.inlineAttributes {
            result.removeAttribute(key, range: range)
        }
        return result
    }

    func presentation(_ strings: PresentationStrings) -> (symbol: String, title: String) {
        switch self {
        case .lineBreak: return ("return", strings.baseLanguageCode.hasPrefix("ru") ? "Перенос строки" : "Insert Line Break")
        case .clear: return ("pencil.slash", strings.baseLanguageCode.hasPrefix("ru") ? "Очистить форматирование" : "Clear Formatting")
        case .bold: return ("bold", strings.TextFormat_Bold)
        case .italic: return ("italic", strings.TextFormat_Italic)
        case .underline: return ("underline", strings.TextFormat_Underline)
        case .strikethrough: return ("strikethrough", strings.TextFormat_Strikethrough)
        case .monospace: return ("M", strings.TextFormat_Monospace)
        case .link: return ("link", strings.TextFormat_Link)
        case .spoiler: return ("eye.slash", strings.TextFormat_Spoiler)
        case .quote: return ("text.quote", strings.TextFormat_Quote)
        case .code: return ("curlybraces", strings.TextFormat_Code)
        case .pullQuote: return ("quote.bubble", strings.RichText_MenuPullquote)
        }
    }
}

/// A temporary override of UIKit's typing attributes, scoped to one caret.
/// The legacy editor recreates typing attributes after a change, dropping e.g.
/// underline. Keep explicit OFF as well as ON until the user moves the caret.
struct JerkgramFormattingTyping {
    private(set) var changes: [NSAttributedString.Key: Bool] = [:]
    var position: Int?

    mutating func toggle(_ command: JerkgramFormatCommand, attributes: [NSAttributedString.Key: Any]) {
        if command == .clear {
            for key in JerkgramFormatCommand.inlineAttributes {
                self.changes[key] = false
            }
        } else if let key = command.typingAttribute {
            let enabled = attributes[key] == nil
            self.changes[key] = enabled
            if enabled && command == .spoiler {
                self.changes[ChatTextInputAttributes.monospace] = false
            } else if enabled && command == .monospace {
                self.changes[ChatTextInputAttributes.spoiler] = false
            }
        }
    }

    func apply(to editor: ChatRichTextInputNode) {
        guard !self.changes.isEmpty else { return }
        var attributes = editor.inputTypingAttributes
        var changed = false
        for (key, enabled) in self.changes where (attributes[key] != nil) != enabled {
            if enabled {
                attributes[key] = true
            } else {
                attributes.removeValue(forKey: key)
            }
            changed = true
        }
        if changed {
            editor.inputTypingAttributes = attributes
        }
    }
}

struct JerkgramFormattingSelection: Equatable {
    let isSecret: Bool
    let isNative: Bool
    let hasSelection: Bool
    private let inline: Bool
    private let italic: Bool
    private let monospace: Bool
    private let active: [NSAttributedString.Key: Bool]

    init(editor: ChatRichTextInputNode, isSecret: Bool, hasSelection: Bool, typing: JerkgramFormattingTyping) {
        self.isSecret = isSecret
        self.isNative = editor.usesNativeRichTextEngine
        self.hasSelection = hasSelection
        // Never flatten a rich document to inspect the caret or a table selection.
        self.inline = hasSelection && editor.canPerformFormatAction(.bold)
        self.italic = hasSelection && editor.canPerformFormatAction(.italic)
        self.monospace = hasSelection && editor.canPerformFormatAction(.monospace)
        if hasSelection, !self.isNative, let view = editor.glyphHostTextView, view.markedTextRange == nil {
            self.active = Self.selectedStyles(in: view.textStorage, range: view.selectedRange)
        } else if !hasSelection, !self.isNative {
            // Match the attributes the editor will toggle at the caret. An
            // explicit OFF still wins when UIKit restores the preceding run.
            var active = typing.changes
            if editor.glyphHostTextView?.markedTextRange == nil {
                let attributes = editor.inputTypingAttributes
                for key in JerkgramFormatCommand.inlineAttributes where active[key] == nil && attributes[key] != nil {
                    active[key] = true
                }
            }
            self.active = active
        } else {
            self.active = [:]
        }
    }

    // Only inspect selected legacy runs. A fully styled selection highlights
    // its key; a partial overlap still matters for the spoiler/monospace veto.
    private static func selectedStyles(in text: NSAttributedString, range: NSRange) -> [NSAttributedString.Key: Bool] {
        guard range.length > 0, range.location >= 0, range.location <= text.length - range.length else { return [:] }
        var result: [NSAttributedString.Key: Bool] = [:]
        text.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attributes, run, _ in
            for key in JerkgramFormatCommand.inlineAttributes {
                if attributes[key] != nil {
                    if result[key] == nil { result[key] = run.location == range.location }
                } else if result[key] == true {
                    result[key] = false
                }
            }
        }
        return result
    }

    func shows(_ command: JerkgramFormatCommand) -> Bool {
        switch command {
        case .quote, .spoiler: return !self.isSecret
        case .pullQuote: return self.isNative && !self.isSecret
        default: return true
        }
    }

    func enables(_ command: JerkgramFormatCommand) -> Bool {
        guard self.shows(command) else { return false }
        if command == .lineBreak { return true }
        if !self.hasSelection {
            // The structure-aware editor has no public typing-attribute setter.
            return !self.isNative && (command.typingAttribute != nil || command == .clear)
        }
        switch command {
        case .italic: return self.italic
        case .monospace: return self.monospace && self.active[ChatTextInputAttributes.spoiler] == nil
        case .spoiler: return self.inline && self.active[ChatTextInputAttributes.monospace] == nil
        case .clear, .quote, .pullQuote, .code: return true
        default: return self.inline
        }
    }

    func isSelected(_ command: JerkgramFormatCommand) -> Bool {
        guard let key = command.typingAttribute else { return false }
        return self.active[key] == true
    }
}

/// The first two keys stay put while formatting scrolls in whole key widths.
/// At very small split-view widths all controls scroll together.
struct JerkgramFormattingLayout {
    static let height: CGFloat = 64.0
    static let target: CGFloat = 44.0
    static let keySize: CGFloat = 35.0

    static func reservedHeight(width: CGFloat, availableHeight: CGFloat, minimumInputHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard width >= 2.0 * self.target + 16.0 else { return 0.0 }
        let room = floor(availableHeight - minimumInputHeight)
        if room >= self.target {
            return min(self.height, room)
        }
        // Chat normally keeps 120 pt for history. On short screens with a
        // reply preview, allow one compact row if a message still fits above.
        return viewportHeight >= minimumInputHeight + self.target + 44.0 ? self.target : 0.0
    }

    let buttonWidth: CGFloat
    let inset: CGFloat
    let pinned: Int
    let scrollOrigin: CGFloat
    let scrollWidth: CGFloat
    let contentWidth: CGFloat

    init(width: CGFloat, count: Int) {
        let gap: CGFloat = width >= 4.0 * Self.target + 36.0 ? 20.0 : 0.0
        let available = max(0.0, width - gap - 16.0)
        let visible = max(1, min(count, Int(available / Self.target)))
        self.pinned = gap > 0.0 && visible >= 4 ? 2 : 0
        self.buttonWidth = max(Self.target, min(50.0, floor(available / CGFloat(visible))))
        self.inset = max(8.0, floor((width - gap - CGFloat(visible) * self.buttonWidth) * 0.5))
        self.scrollOrigin = self.inset + CGFloat(self.pinned) * self.buttonWidth + gap
        self.scrollWidth = CGFloat(visible - self.pinned) * self.buttonWidth
        self.contentWidth = CGFloat(max(visible, count) - self.pinned) * self.buttonWidth
    }

    func snappedOffset(_ offset: CGFloat) -> CGFloat {
        return min(self.contentWidth - self.scrollWidth, max(0.0, (offset / self.buttonWidth).rounded() * self.buttonWidth))
    }
}

/// A keyboard-style sibling of the entire composer, not a child of the text
/// field or an inputAccessoryView. Layout and keyboard dismissal stay in chat.
final class JerkgramFormattingToolbar: UIInputView, UIScrollViewDelegate {
    private final class Strip: UIScrollView {
        override func touchesShouldCancel(in view: UIView) -> Bool {
            return view is UIControl || super.touchesShouldCancel(in: view)
        }
    }

    private final class Key: UIButton {
        private let face = UIView()
        var dark: Bool = false
        override var isHighlighted: Bool { didSet { self.updateAppearance() } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.face.layer.cornerRadius = 8.0
            self.face.layer.cornerCurve = .continuous
            self.face.isUserInteractionEnabled = false
            self.insertSubview(self.face, at: 0)
            self.showsLargeContentViewer = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if self.subviews.first !== self.face {
                self.sendSubviewToBack(self.face)
            }
            let size = JerkgramFormattingLayout.keySize
            self.face.frame = CGRect(x: self.bounds.midX - size * 0.5, y: self.bounds.midY - size * 0.5, width: size, height: size)
        }

        func updateAppearance() {
            let reversed = self.isHighlighted || self.isSelected
            let lightGlyph = self.dark != reversed
            // Keep the entire key visible before a selection. Only the glyph
            // changes contrast, including under the keyboard's dark appearance.
            let glyph = lightGlyph ? UIColor.white : UIColor.black
            let muted = UIColor(white: lightGlyph ? 0.74 : 0.40, alpha: 1.0)
            self.tintColor = self.isEnabled ? glyph : muted
            self.setTitleColor(glyph, for: .normal)
            self.setTitleColor(muted, for: .disabled)
            self.face.backgroundColor = lightGlyph ? UIColor(white: 0.24, alpha: 1.0) : .white
        }
    }

    private let strip = Strip()
    private var buttons: [(JerkgramFormatCommand, Key)] = []
    private var strings: PresentationStrings?
    private var selection: JerkgramFormattingSelection?
    private var previousButtonWidth: CGFloat = 0.0
    private let action: (JerkgramFormatCommand) -> Void

    init(action: @escaping (JerkgramFormatCommand) -> Void) {
        self.action = action
        super.init(frame: .zero, inputViewStyle: .keyboard)
        self.clipsToBounds = true
        self.layer.cornerCurve = .continuous
        self.layer.cornerRadius = 14.0
        self.disablesInteractiveTransitionGestureRecognizer = true
        self.disablesInteractiveKeyboardGestureRecognizer = true
        self.disablesInteractiveModalDismiss = true
        self.accessibilityIdentifier = "Jerkgram.Formatting"
        self.addInteraction(UILargeContentViewerInteraction())
        self.strip.contentInsetAdjustmentBehavior = .never
        self.strip.delaysContentTouches = false
        self.strip.showsHorizontalScrollIndicator = false
        self.strip.showsVerticalScrollIndicator = false
        self.strip.scrollsToTop = false
        self.strip.decelerationRate = .fast
        self.strip.delegate = self
        self.addSubview(self.strip)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(selection: JerkgramFormattingSelection, strings: PresentationStrings, dark: Bool) {
        let rebuild = self.selection?.isNative != selection.isNative || self.selection?.isSecret != selection.isSecret || self.strings !== strings
        let appearance: UIUserInterfaceStyle = dark ? .dark : .light
        let changedTheme = self.overrideUserInterfaceStyle != appearance
        if changedTheme {
            self.overrideUserInterfaceStyle = appearance
        }
        if rebuild {
            self.strings = strings
            for (_, button) in self.buttons {
                button.removeFromSuperview()
            }
            self.buttons.removeAll(keepingCapacity: true)
            let config = UIImage.SymbolConfiguration(pointSize: 16.0, weight: .medium)
            for command in JerkgramFormatCommand.allCases where selection.shows(command) {
                let item = command.presentation(strings)
                let button = Key(frame: .zero)
                if command == .monospace {
                    button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 17.0, weight: .medium)
                    button.setTitle("M", for: .normal)
                } else {
                    let image = UIImage(systemName: item.symbol, withConfiguration: config)
                        ?? UIImage(systemName: command == .clear ? "xmark" : "textformat", withConfiguration: config)
                    button.setImage(image, for: .normal)
                    button.setImage(image, for: .disabled)
                    button.largeContentImage = image
                }
                button.accessibilityLabel = item.title
                button.accessibilityIdentifier = "Jerkgram.Formatting." + command.rawValue
                button.largeContentTitle = item.title
                button.addTarget(self, action: #selector(self.pressed(_:)), for: .touchUpInside)
                self.buttons.append((command, button))
            }
            self.strip.contentOffset = .zero
            self.setNeedsLayout()
        }
        if rebuild || changedTheme || self.selection != selection {
            self.selection = selection
            for (command, button) in self.buttons {
                button.dark = dark
                button.isEnabled = selection.enables(command)
                button.isSelected = selection.isSelected(command)
                button.updateAppearance()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !self.buttons.isEmpty, self.bounds.width > 0 else { return }
        let layout = JerkgramFormattingLayout(width: self.bounds.width, count: self.buttons.count)
        let offset = self.previousButtonWidth > 0.0 ? self.strip.contentOffset.x / self.previousButtonWidth : 0.0
        let size = CGSize(width: layout.contentWidth, height: self.bounds.height)
        let frame = CGRect(x: layout.scrollOrigin, y: 0.0, width: layout.scrollWidth, height: size.height)
        if self.strip.frame != frame || self.strip.contentSize != size || self.previousButtonWidth != layout.buttonWidth {
            self.strip.frame = frame
            self.strip.contentSize = size
            self.strip.contentOffset = CGPoint(x: layout.snappedOffset(offset * layout.buttonWidth), y: 0.0)
            self.previousButtonWidth = layout.buttonWidth
        }
        for (index, item) in self.buttons.enumerated() {
            let pinned = index < layout.pinned
            let parent: UIView = pinned ? self : self.strip
            if item.1.superview !== parent {
                if pinned {
                    self.insertSubview(item.1, belowSubview: self.strip)
                } else {
                    self.strip.addSubview(item.1)
                }
            }
            let x = pinned ? layout.inset + layout.buttonWidth * CGFloat(index) : layout.buttonWidth * CGFloat(index - layout.pinned)
            item.1.frame = CGRect(x: x, y: 0.0, width: layout.buttonWidth, height: size.height)
        }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        let layout = JerkgramFormattingLayout(width: self.bounds.width, count: self.buttons.count)
        targetContentOffset.pointee.x = layout.snappedOffset(targetContentOffset.pointee.x)
    }

    @objc private func pressed(_ sender: UIButton) {
        guard sender.isEnabled, let (command, _) = self.buttons.first(where: { $0.1 === sender }) else { return }
        self.action(command)
    }
}
