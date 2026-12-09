import Foundation
import UIKit
import Display
import AsyncDisplayKit
import TelegramCore
import AccountContext
import TelegramPresentationData
import TelegramStringFormatting
import ComponentFlow
import ViewControllerComponent
import SheetComponent
import BalancedTextComponent
import GlassBarButtonComponent
import BundleIconComponent
import ListItemComponentAdaptor

// Data-only generator for the original ListItemComponentAdaptor.
private final class JerkgramHistoryVersionItem: ListItemComponentAdaptor.ItemGenerator {
    let context: AccountContext
    let data: PresentationData
    let message: EngineMessage
    init(context: AccountContext, data: PresentationData, message: EngineMessage) {
        self.context = context; self.data = data; self.message = message
    }
    static func == (lhs: JerkgramHistoryVersionItem, rhs: JerkgramHistoryVersionItem) -> Bool {
        return lhs.context === rhs.context && lhs.data.theme === rhs.data.theme && lhs.message == rhs.message
    }
    func item() -> ListViewItem {
        let d = self.data
        return self.context.sharedContext.makeChatMessagePreviewItem(context: self.context, messages: [self.message], theme: d.theme, strings: d.strings, wallpaper: d.chatWallpaper, fontSize: d.chatFontSize, chatBubbleCorners: d.chatBubbleCorners, dateTimeFormat: d.dateTimeFormat, nameOrder: d.nameDisplayOrder, forcedResourceStatus: nil, tapMessage: nil, clickThroughMessage: nil, backgroundNode: nil, availableReactions: nil, accountPeer: nil, isCentered: false, isPreview: false, isStandalone: false, rank: nil, rankRole: nil, isGiftMessageComposerPreview: false, activateGiftMessageInput: nil)
    }
}

private func jerkgramPreviewVersions(_ base: EngineMessage) -> [EngineMessage] {
    let message = base._asMessage()
    guard let attribute = message.attributes.compactMap({ $0 as? GhostBaseMessageAttribute }).first else { return [] }
    return attribute.editHistoryTexts.enumerated().map { index, text in
        let dates = attribute.editHistoryDates
        let timestamp = index < dates.count ? (Int32(dates[index]) ?? message.timestamp) : message.timestamp
        var attributes: [EngineMessage.Attribute] = []
        let entities = attribute.entitiesForEditVersion(index)
        if !entities.isEmpty { attributes.append(TextEntitiesMessageAttribute(entities: entities)) }
        return EngineMessage(EngineRawMessage(stableId: UInt32(index + 1), stableVersion: 0, id: EngineMessage.Id(peerId: base.id.peerId, namespace: base.id.namespace, id: Int32(index + 1)), globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: timestamp, flags: [.Incoming], tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: message.author, text: text, attributes: attributes, media: attribute.inlineStickerFilesForEditVersion(index), peers: message.peers, associatedMessages: message.associatedMessages, associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:]))
    }
}

// Content uses original ChatRankInfoSheetContent title/close layout and native
// ListItemComponentAdaptor. Only rank explanation/actions become version data.
private final class JerkgramPreviewHistorySheetContent: CombinedComponent {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    let context: AccountContext
    let message: EngineMessage
    let title: String
    let getController: () -> ViewController?
    let dismiss: () -> Void
    init(context: AccountContext, message: EngineMessage, title: String, getController: @escaping () -> ViewController?, dismiss: @escaping () -> Void) {
        self.context = context; self.message = message; self.title = title; self.getController = getController; self.dismiss = dismiss
    }
    static func == (lhs: JerkgramPreviewHistorySheetContent, rhs: JerkgramPreviewHistorySheetContent) -> Bool {
        return lhs.context === rhs.context && lhs.message == rhs.message && lhs.title == rhs.title
    }
    static var body: Body {
        let title = Child(BalancedTextComponent.self)
        let labels = [Child(BalancedTextComponent.self), Child(BalancedTextComponent.self)]
        let messages = [Child(ListItemComponentAdaptor.self), Child(ListItemComponentAdaptor.self)]
        let closeButton = Child(GlassBarButtonComponent.self)
        return { context in
            let environment = context.environment[EnvironmentType.self].value
            let component = context.component
            let theme = environment.theme
            let data = component.context.sharedContext.currentPresentationData.with { $0 }
            let textSideInset: CGFloat = 30.0 + environment.safeInsets.left
            var contentSize = CGSize(width: context.availableSize.width, height: 40.0)
            let title = title.update(component: BalancedTextComponent(text: .plain(NSAttributedString(string: component.title, font: Font.bold(24.0), textColor: theme.actionSheet.primaryTextColor)), horizontalAlignment: .center, maximumNumberOfLines: 0, lineSpacing: 0.1), availableSize: CGSize(width: context.availableSize.width - textSideInset * 2.0, height: context.availableSize.height), transition: .immediate)
            context.add(title.position(CGPoint(x: context.availableSize.width / 2.0, y: contentSize.height + title.size.height / 2.0)))
            contentSize.height += title.size.height + 12.0
            let ru = environment.strings.baseLanguageCode.lowercased().hasPrefix("ru")
            for (index, message) in jerkgramPreviewVersions(component.message).prefix(2).enumerated() {
                let versionTitle = index == 0 ? (ru ? "Исходная версия" : "Original Version") : (ru ? "Изменённая версия" : "Edited Version")
                let date = stringForFullDate(timestamp: message.timestamp, strings: environment.strings, dateTimeFormat: environment.dateTimeFormat)
                let label = labels[index].update(component: BalancedTextComponent(text: .plain(NSAttributedString(string: versionTitle + " · " + date, font: Font.regular(13.0), textColor: theme.actionSheet.secondaryTextColor)), horizontalAlignment: .center, maximumNumberOfLines: 0), availableSize: CGSize(width: context.availableSize.width - 32.0, height: context.availableSize.height), transition: .immediate)
                context.add(label.position(CGPoint(x: context.availableSize.width / 2.0, y: contentSize.height + label.size.height / 2.0)))
                contentSize.height += label.size.height + 12.0
                let item = messages[index].update(component: ListItemComponentAdaptor(itemGenerator: JerkgramHistoryVersionItem(context: component.context, data: data, message: message), params: ListViewItemLayoutParams(width: context.availableSize.width - 32.0, leftInset: 0.0, rightInset: 0.0, availableHeight: 10000.0, isStandalone: true)), availableSize: CGSize(width: context.availableSize.width - 32.0, height: context.availableSize.height), transition: context.transition)
                context.add(item.position(CGPoint(x: context.availableSize.width / 2.0, y: contentSize.height + item.size.height / 2.0)))
                contentSize.height += item.size.height + 27.0
            }
            let close = closeButton.update(component: GlassBarButtonComponent(size: CGSize(width: 44.0, height: 44.0), backgroundColor: nil, isDark: theme.overallDarkAppearance, state: .glass, component: AnyComponentWithIdentity(id: "close", component: AnyComponent(BundleIconComponent(name: "Navigation/Close", tintColor: theme.chat.inputPanel.panelControlColor))), action: { _ in component.dismiss() }), availableSize: CGSize(width: 44.0, height: 44.0), transition: .immediate)
            context.add(close.position(CGPoint(x: 16.0 + close.size.width / 2.0, y: 16.0 + close.size.height / 2.0)))
            contentSize.height += environment.safeInsets.bottom
            return contentSize
        }
    }
}

final class JerkgramPreviewHistorySheetComponent: CombinedComponent {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    
    let context: AccountContext
    let message: EngineMessage
    let title: String
    
    init(
        context: AccountContext,
        message: EngineMessage,
        title: String
    ) {
        self.context = context
        self.message = message
        self.title = title
    }
    
    static func ==(lhs: JerkgramPreviewHistorySheetComponent, rhs: JerkgramPreviewHistorySheetComponent) -> Bool {
        if lhs.context !== rhs.context {
            return false
        }
        return true
    }
    
    static var body: Body {
        let sheet = Child(SheetComponent<EnvironmentType>.self)
        let animateOut = StoredActionSlot(Action<Void>.self)
        
        let sheetExternalState = SheetComponent<EnvironmentType>.ExternalState()
        
        return { context in
            let environment = context.environment[EnvironmentType.self]
            let controller = environment.controller
            
            let dismiss: (Bool) -> Void = { animated in
                if animated {
                    if let controller = controller() as? JerkgramPreviewHistorySheet {
                        animateOut.invoke(Action { _ in
                            controller.dismiss(completion: nil)
                        })
                    }
                } else {
                    if let controller = controller() as? JerkgramPreviewHistorySheet {
                        controller.dismiss(completion: nil)
                    }
                }
            }
            
            let sheet = sheet.update(
                component: SheetComponent<EnvironmentType>(
                    content: AnyComponent<EnvironmentType>(JerkgramPreviewHistorySheetContent(
                        context: context.component.context,
                        message: context.component.message,
                        title: context.component.title,
                        getController: controller,
                        dismiss: {
                            dismiss(true)
                        }
                    )),
                    style: .glass,
                    backgroundColor: .color(environment.theme.actionSheet.opaqueItemBackgroundColor),
                    followContentSizeChanges: true,
                    clipsContent: true,
                    autoAnimateOut: false,
                    externalState: sheetExternalState,
                    animateOut: animateOut,
                    onPan: {},
                    willDismiss: {}
                ),
                environment: {
                    environment
                    SheetComponentEnvironment(
                        metrics: environment.metrics,
                        deviceMetrics: environment.deviceMetrics,
                        isDisplaying: environment.value.isVisible,
                        isCentered: environment.presentsFloatingPanels,
                        hasInputHeight: !environment.inputHeight.isZero,
                        regularMetricsSize: CGSize(width: 430.0, height: 900.0),
                        dismiss: { animated in
                            dismiss(animated)
                        }
                    )
                },
                availableSize: context.availableSize,
                transition: context.transition
            )
            
            context.add(sheet
                .position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height / 2.0))
            )
            
            if let controller = controller(), !controller.automaticallyControlPresentationContextLayout {
                var sideInset: CGFloat = 0.0
                var bottomInset: CGFloat = max(environment.safeInsets.bottom, sheetExternalState.contentHeight)
                // The centered card's frame only where the sheet is centered (`isCentered` above): iPhone Duo's
                // unfolded landscape is regular width but shows the phone's bottom sheet.
                if environment.presentsFloatingPanels {
                    sideInset = floor((context.availableSize.width - 430.0) / 2.0) - 12.0
                    bottomInset = (context.availableSize.height - sheetExternalState.contentHeight) / 2.0 + sheetExternalState.contentHeight
                }
                
                let layout = ContainerViewLayout(
                    size: context.availableSize,
                    metrics: environment.metrics,
                    deviceMetrics: environment.deviceMetrics,
                    intrinsicInsets: UIEdgeInsets(top: 0.0, left: 0.0, bottom: bottomInset, right: 0.0),
                    safeInsets: UIEdgeInsets(top: 0.0, left: max(sideInset, environment.safeInsets.left), bottom: 0.0, right: max(sideInset, environment.safeInsets.right)),
                    reservedCorners: environment.reservedCorners,
                    division: nil,
                    additionalInsets: .zero,
                    statusBarHeight: environment.fullStatusBarHeight,
                    inputHeight: nil,
                    inputHeightIsInteractivellyChanging: false,
                    inVoiceOver: false,
                    presentedInFormSheet: false
                )
                controller.presentationContext.containerLayoutUpdated(layout, transition: context.transition.containedViewLayoutTransition)
            }
            
            return context.availableSize
        }
    }
}

public final class JerkgramPreviewHistorySheet: ViewControllerComponentContainer {
    private let context: AccountContext
    fileprivate let completion: (() -> Void)?
    
    public init(
        context: AccountContext,
        message: EngineMessage,
        title: String,
        completion: (() -> Void)?
    ) {
        self.context = context
        self.completion = completion
        
        super.init(
            context: context,
            component: JerkgramPreviewHistorySheetComponent(
                context: context,
                message: message,
                title: title
            ),
            navigationBarAppearance: .none,
            statusBarStyle: .ignore,
            theme: .default
        )
        
        self.navigationPresentation = .flatModal
        self.automaticallyControlPresentationContextLayout = false
    }
    
    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
    }
    
    public override func viewDidLoad() {
        super.viewDidLoad()
        
        self.view.disablesInteractiveModalDismiss = true
    }
    

    public func dismissAnimated() {
        if let view = self.node.hostView.findTaggedView(tag: SheetComponent<ViewControllerComponentContainer.Environment>.View.Tag()) as? SheetComponent<ViewControllerComponentContainer.Environment>.View {
            view.dismissAnimated()
        }
    }
}
