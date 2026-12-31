import Foundation
import UIKit
import Display
import TelegramPresentationData
import TelegramCore
import AccountContext
import ComponentFlow
import AnimatedTextComponent

public enum UndoOverlayContent {
    /// In the text of `actionSucceeded`: the character the Gram icon is drawn in place of (a private-use one, so no
    /// text carries it by chance).
    public static let gramIconPlaceholder: String = "\u{E0F8}"

    case removedChat(context: AccountContext, title: NSAttributedString, text: String?)
    case archivedChat(peerId: Int64, title: String, text: String, undo: Bool)
    case hidArchive(title: String, text: String, undo: Bool)
    case revealedArchive(title: String, text: String, undo: Bool)
    case succeed(text: String, timeout: Double?, customUndoText: String?)
    case info(title: String?, text: String, timeout: Double?, customUndoText: String?)
    case emoji(name: String, text: String, interactive: Bool = false)
    case swipeToReply(title: String, text: String)
    case actionSucceeded(title: String?, text: String, cancel: String?, destructive: Bool)
    case stickersModified(title: String, text: String, undo: Bool, info: StickerPackCollectionInfo, topItem: StickerPackItem?, context: AccountContext)
    case dice(dice: TelegramMediaDice, context: AccountContext, text: String, action: String?, changeAction: String?)
    case chatAddedToFolder(context: AccountContext, chatTitle: String, folderTitle: NSAttributedString)
    case chatRemovedFromFolder(context: AccountContext, chatTitle: String, folderTitle: NSAttributedString)
    case messagesUnpinned(title: String, text: String, undo: Bool, isHidden: Bool)
    case setProximityAlert(title: String, text: String, cancelled: Bool)
    case invitedToVoiceChat(context: AccountContext, peer: EnginePeer, title: String?, text: String, action: String?, duration: Double)
    case linkCopied(title: String?, text: String)
    case banned(text: String)
    case importedMessage(text: String)
    case audioRate(rate: CGFloat, text: String)
    case forward(savedMessages: Bool, text: String)
    case autoDelete(isOn: Bool, title: String?, text: String, customUndoText: String?)
    case gigagroupConversion(text: String)
    case linkRevoked(text: String)
    case voiceChatRecording(text: String)
    case voiceChatFlag(text: String)
    case voiceChatCanSpeak(text: String)
    case sticker(context: AccountContext, file: TelegramMediaFile, loop: Bool, title: String?, text: String, undoText: String?, customAction: (() -> Void)?)
    case customEmoji(context: AccountContext, file: TelegramMediaFile, loop: Bool, title: String?, text: String, undoText: String?, customAction: (() -> Void)?)
    case copy(text: String)
    case mediaSaved(text: String)
    case paymentSent(currencyValue: String, itemTitle: String)
    case starsSent(context: AccountContext, title: String, text: [AnimatedTextComponent.Item], hasUndo: Bool)
    case inviteRequestSent(title: String, text: String)
    case image(image: UIImage, title: String?, text: String, round: Bool, undoText: String?)
    case notificationSoundAdded(title: String, text: String, action: (() -> Void)?)
    case universal(animation: String, scale: CGFloat, colors: [String: UIColor], title: String?, text: String, customUndoText: String?, timeout: Double?)
    case universalWithEntities(context: AccountContext, animation: String, scale: CGFloat, colors: [String: UIColor], title: NSAttributedString?, text: NSAttributedString, animateEntities: Bool, customUndoText: String?, timeout: Double?)
    case universalImage(image: UIImage, size: CGSize?, title: String?, text: String, customUndoText: String?, timeout: Double?)
    case premiumPaywall(title: String?, text: String, customUndoText: String?, timeout: Double?, linkAction: ((String) -> Void)?)
    case peers(context: AccountContext, peers: [EnginePeer], title: String?, text: String, customUndoText: String?)
    case messageTagged(context: AccountContext, isSingleMessage: Bool, customEmoji: TelegramMediaFile, isBuiltinReaction: Bool, customUndoText: String?)
    case media(context: AccountContext, file: FileMediaReference, title: String?, text: String, undoText: String?, customAction: (() -> Void)?)
    case progress(progress: CGFloat, title: String, text: String, undoText: String?)
}

public enum UndoOverlayAction {
    case info
    case undo
    case commit
}

public final class UndoOverlayControllerAdditionalViewInteraction {
    public let disableTimeout: () -> Void
    public let dismiss: () -> Void
    
    public init(disableTimeout: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.disableTimeout = disableTimeout
        self.dismiss = dismiss
    }
}

public protocol UndoOverlayControllerAdditionalView: UIView {
    var interaction: UndoOverlayControllerAdditionalViewInteraction? { get set }
    
    func update(size: CGSize, transition: ContainedViewLayoutTransition)
}

public final class UndoOverlayController: ViewController {
    public enum Position {
        case top
        case bottom
    }
    
    public struct Appearance {
        public var isNarrow: Bool?
        public var isBlurred: Bool?
        public var sideInset: CGFloat?
        public var bottomInset: CGFloat?
        
        public init(isNarrow: Bool? = nil, isBlurred: Bool? = nil, sideInset: CGFloat? = nil, bottomInset: CGFloat? = nil) {
            self.isNarrow = isNarrow
            self.isBlurred = isBlurred
            self.sideInset = sideInset
            self.bottomInset = bottomInset
        }
    }
    
    private let presentationData: PresentationData
    public var content: UndoOverlayContent {
        didSet {
            (self.displayNode as! UndoOverlayControllerNode).updateContent(self.content)
        }
    }
    private let elevatedLayout: Bool
    private let position: Position
    private let animateInAsReplacement: Bool
    private var action: (UndoOverlayAction) -> Bool
    private let additionalView: (() -> UndoOverlayControllerAdditionalView?)?
    
    private let appearance: Appearance?
    private var didPlayPresentationAnimation = false
    private var dismissed = false
    
    public var keepOnParentDismissal = false

    // For destructive work that must never be accelerated by another
    // overlay replacing this one. Normal Telegram overlays keep their
    // existing commit-on-replacement behaviour.
    public var cancelOnInterruption = false
    public var countdownInterrupted: (() -> Void)?
    private var countdownResolved = false
    // A window can stack another toast without dismissing the previous
    // controller. Only opt-in panels occupy a slot. UIKit calls this on
    // the main thread, and neither the window nor the panel is retained.
    private static let countdowns = NSMapTable<UIWindow, UndoOverlayController>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private weak var countdownWindow: UIWindow?

    private func registerPresentation() {
        guard let window = self.viewIfLoaded?.window else { return }
        let previous = Self.countdowns.object(forKey: window)
        if self.cancelOnInterruption && !self.countdownResolved {
            self.countdownWindow = window
            Self.countdowns.setObject(self, forKey: window)
        }
        if let previous, previous !== self { previous.dismiss() }
    }

    private func reportAction(_ value: UndoOverlayAction, fromNode: Bool = false) -> Bool {
        guard value != .info else { return self.action(value) }
        // The timer can still fire while an Undo or replacement animation fades out.
        if !self.cancelOnInterruption {
            guard case .removedChat = self.content else { return self.action(value) }
        }
        guard !self.countdownResolved else { return false }
        self.countdownResolved = true
        guard self.cancelOnInterruption else { return self.action(value) }
        let userCancelled = value == .undo && fromNode
        guard let window = self.countdownWindow, Self.countdowns.object(forKey: window) === self else {
            if !userCancelled { self.countdownInterrupted?() }
            return self.action(.undo)
        }
        Self.countdowns.removeObject(forKey: window)
        let expired = value == .commit && fromNode && self.didPlayPresentationAnimation
            && !self.dismissed && self.viewIfLoaded?.window === window
            && (self.displayNode as? UndoOverlayControllerNode)?.canFinishCountdown == true
        if !userCancelled && !expired { self.countdownInterrupted?() }
        return self.action(expired ? .commit : .undo)
    }
    
    public var tag: Any?
    
    public init(presentationData: PresentationData, content: UndoOverlayContent, elevatedLayout: Bool = false, position: Position = .bottom, animateInAsReplacement: Bool = false, appearance: Appearance? = nil, action: @escaping (UndoOverlayAction) -> Bool, additionalView: (() -> UndoOverlayControllerAdditionalView?)? = nil) {
        self.presentationData = presentationData
        self.content = content
        self.elevatedLayout = elevatedLayout
        self.position = position
        self.animateInAsReplacement = animateInAsReplacement
        self.appearance = appearance
        self.action = action
        self.additionalView = additionalView
        
        super.init(navigationBarPresentationData: nil)
        
        self.statusBar.statusBarStyle = .Ignore
    }
    
    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override public func loadDisplayNode() {
        self.displayNode = UndoOverlayControllerNode(presentationData: self.presentationData, content: self.content, elevatedLayout: self.elevatedLayout, placementPosition: self.position, appearance: self.appearance, additionalView: self.additionalView, action: { [weak self] value in
            return self?.reportAction(value, fromNode: true) ?? false
        }, dismiss: { [weak self] in
            self?.dismiss()
        })
        self.displayNodeDidLoad()
    }
    
    public func dismissWithCommitAction() {
        let _ = self.reportAction(.commit)
        self.dismiss()
    }
    
    public func dismissWithCommitActionAndReplacementAnimation() {
        let _ = self.reportAction(.commit)
        (self.displayNode as! UndoOverlayControllerNode).animateOutWithReplacement(completion: { [weak self] in
            self?.presentingViewController?.dismiss(animated: false, completion: nil)
        })
    }
    
    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        
        if !self.didPlayPresentationAnimation {
            self.didPlayPresentationAnimation = true
            self.registerPresentation()
            (self.displayNode as! UndoOverlayControllerNode).animateIn(asReplacement: self.animateInAsReplacement)
        }
    }
    
    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if self.cancelOnInterruption { _ = self.reportAction(.undo) }
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        
        (self.displayNode as! UndoOverlayControllerNode).containerLayoutUpdated(layout: layout, transition: transition)
    }
    
    override public func dismiss(completion: (() -> Void)? = nil) {
        guard !self.dismissed else {
            return
        }
        self.dismissed = true
        if self.cancelOnInterruption { _ = self.reportAction(.undo) }
        (self.displayNode as! UndoOverlayControllerNode).animateOut(completion: { [weak self] in
            self?.presentingViewController?.dismiss(animated: false, completion: nil)
            completion?()
        })
    }
}
