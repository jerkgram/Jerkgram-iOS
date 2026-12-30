// Header/scroll composition extracted from PremiumIntroScreen.swift (Telegram iOS 13.2).
// No purchase state, subscription probing or entitlement mutation belongs to this local screen.
import Foundation
import UIKit
import Display
import ComponentFlow
import SwiftSignalKit
import TelegramPresentationData
import AccountContext
import ViewControllerComponent
import MultilineTextComponent
import ListSectionComponent
import ListActionItemComponent
import ScrollComponent
import PremiumStarComponent
import EdgeEffect

public struct JerkgramLocalPremiumRow: Equatable {
    public let key: String
    public let title: String
    public let value: Bool?
    public let enabled: Bool
    public init(key: String, title: String, value: Bool?, enabled: Bool = true) {
        self.key = key; self.title = title; self.value = value; self.enabled = enabled
    }
}
public struct JerkgramLocalPremiumSection: Equatable {
    public let title: String
    public let footer: String
    public let fontSize: CGFloat
    public let rows: [JerkgramLocalPremiumRow]
    public init(title: String, footer: String = "", fontSize: CGFloat = 17.0, rows: [JerkgramLocalPremiumRow]) {
        self.title = title; self.footer = footer; self.rows = rows
        self.fontSize = fontSize
    }
}
private final class LocalPremiumContent: CombinedComponent {
    typealias EnvironmentType = (ViewControllerComponentContainer.Environment, ScrollChildEnvironment)
    let sections: [JerkgramLocalPremiumSection]
    let action: (String, Bool?) -> Void
    init(sections: [JerkgramLocalPremiumSection], action: @escaping (String, Bool?) -> Void) {
        self.sections = sections; self.action = action
    }
    static func ==(lhs: LocalPremiumContent, rhs: LocalPremiumContent) -> Bool { lhs.sections == rhs.sections }
    static var body: Body {
        let overscroll = Child(Rectangle.self)
        let fade = Child(RoundedRectangle.self)
        let sections = ChildMap(environment: Empty.self, keyedBy: Int.self)
        return { context in
            let environment = context.environment[ViewControllerComponentContainer.Environment.self].value
            let scrollEnvironment = context.environment[ScrollChildEnvironment.self].value
            let theme = environment.theme
            let availableWidth = context.availableSize.width
            let bandCenterX = environment.safeInsets.left + (availableWidth - environment.safeInsets.left - environment.safeInsets.right) / 2.0
            var topBackgroundColor = theme.list.plainBackgroundColor
            let bottomBackgroundColor = theme.list.blocksBackgroundColor
            if theme.overallDarkAppearance { topBackgroundColor = bottomBackgroundColor }
            let overscroll = overscroll.update(component: Rectangle(color: topBackgroundColor), availableSize: CGSize(width: availableWidth, height: 1000), transition: context.transition)
            context.add(overscroll.position(CGPoint(x: overscroll.size.width / 2.0, y: -overscroll.size.height / 2.0)))
            let fade = fade.update(component: RoundedRectangle(colors: [topBackgroundColor, bottomBackgroundColor], cornerRadius: 0.0, gradientDirection: .vertical), availableSize: CGSize(width: availableWidth, height: 300), transition: context.transition)
            context.add(fade.position(CGPoint(x: fade.size.width / 2.0, y: fade.size.height / 2.0)))
            // Original intro content baseline: header and collapsing title occupy the same band.
            var height: CGFloat = 183.0 + 10.0 + environment.navigationHeight - 56.0
            let width = max(0.0, availableWidth - 32.0 - environment.safeInsets.left - environment.safeInsets.right)
            let perform = context.component.action
            for (index, section) in context.component.sections.enumerated() {
                let items = section.rows.map { row -> AnyComponentWithIdentity<Empty> in
                    let accessory: ListActionItemComponent.Accessory?
                    if let value = row.value {
                        accessory = .toggle(ListActionItemComponent.Toggle(style: .regular, isOn: value, isInteractive: row.enabled, isEnabled: row.enabled, action: { value in
                            if row.enabled { perform(row.key, value) }
                        }))
                    } else { accessory = .arrow }
                    return AnyComponentWithIdentity(id: row.key, component: AnyComponent(ListActionItemComponent(
                        theme: theme, style: .glass,
                        title: AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: row.title, font: Font.regular(section.fontSize), textColor: row.enabled ? theme.list.itemPrimaryTextColor : theme.list.itemDisabledTextColor)), maximumNumberOfLines: 0)),
                        accessory: accessory,
                        action: row.enabled ? { _ in perform(row.key, row.value.map { !$0 }) } : nil
                    )))
                }
                func label(_ text: String) -> AnyComponent<Empty>? {
                    if text.isEmpty { return nil }
                    return AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: text, font: Font.regular(max(12.0, floor(section.fontSize * 13.0 / 17.0))), textColor: theme.list.freeTextColor)), maximumNumberOfLines: 0))
                }
                let sectionView = sections[index].update(component: AnyComponent(ListSectionComponent(theme: theme, style: .glass, header: label(section.title), footer: label(section.footer), items: items)), availableSize: CGSize(width: width, height: context.availableSize.height), transition: context.transition)
                context.add(sectionView.position(CGPoint(x: bandCenterX, y: height + sectionView.size.height / 2.0)))
                height += sectionView.size.height + 24.0
            }
            return CGSize(width: availableWidth, height: height + scrollEnvironment.insets.bottom)
        }
    }
}
private final class LocalPremiumScreenComponent: CombinedComponent {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    let overNavigationContainer: UIView
    let initial: [JerkgramLocalPremiumSection]
    let updates: Signal<[JerkgramLocalPremiumSection], NoError>
    let titleText: String
    let action: (String, Bool?) -> Void
    init(overNavigationContainer: UIView, title: String, initial: [JerkgramLocalPremiumSection], updates: Signal<[JerkgramLocalPremiumSection], NoError>, action: @escaping (String, Bool?) -> Void) {
        self.overNavigationContainer = overNavigationContainer; self.titleText = title; self.initial = initial; self.updates = updates; self.action = action
    }
    static func ==(lhs: LocalPremiumScreenComponent, rhs: LocalPremiumScreenComponent) -> Bool { lhs === rhs }
    final class State: ComponentState {
        var sections: [JerkgramLocalPremiumSection]
        var topContentOffset: CGFloat?
        let scrollExternalState = ScrollComponent<ViewControllerComponentContainer.Environment>.ExternalState()
        private var disposable: Disposable?
        init(component: LocalPremiumScreenComponent) {
            self.sections = component.initial
            super.init()
            self.disposable = (component.updates |> deliverOnMainQueue).start(next: { [weak self] sections in
                guard let self, self.sections != sections else { return }
                self.sections = sections
                self.updated(transition: .immediate)
            })
        }
        deinit { self.disposable?.dispose() }
    }
    func makeState() -> State { State(component: self) }
    static var body: Body {
        let background = Child(Rectangle.self)
        let scrollContent = Child(ScrollComponent<EnvironmentType>.self)
        let star = Child(PremiumStarComponent.self)
        let title = Child(MultilineTextComponent.self)
        let topEdgeEffect = Child(EdgeEffectComponent.self)
        return { context in
            let environment = context.environment[EnvironmentType.self].value
            let state = context.state
            let background = background.update(component: Rectangle(color: environment.theme.list.blocksBackgroundColor), environment: {}, availableSize: context.availableSize, transition: context.transition)
            let topInset: CGFloat = environment.navigationHeight - 56.0
            let headerSize = CGSize(width: min(414.0, context.availableSize.width), height: 220.0)
            let headerOriginY = topInset - 30.0
            // iPhone Duo: the header and the titles are centered in the band between the side safe
            // insets (one of them is the side strip), and the titles narrowed by the difference. With equal
            // insets this is the full width's center and width.
            let bandCenterX = environment.safeInsets.left + (context.availableSize.width - environment.safeInsets.left - environment.safeInsets.right) / 2.0
            let bandWidthReduction = abs(environment.safeInsets.left - environment.safeInsets.right)
            let headerVisibleOriginY = headerOriginY - (state.topContentOffset ?? 0.0)
            let starIsVisible = headerVisibleOriginY + headerSize.height > 0.0 && headerVisibleOriginY < context.availableSize.height


            let title = title.update(component: MultilineTextComponent(text: .plain(NSAttributedString(string: environment.strings.jerkgram.localPremium, font: Font.bold(28.0), textColor: environment.theme.rootController.navigationBar.primaryTextColor)), horizontalAlignment: .center, maximumNumberOfLines: 1), availableSize: CGSize(width: context.availableSize.width - bandWidthReduction, height: context.availableSize.height), transition: context.transition)
            let scrollContent = scrollContent.update(component: ScrollComponent<EnvironmentType>(
                content: AnyComponent(LocalPremiumContent(sections: state.sections, action: context.component.action)), externalState: state.scrollExternalState,
                contentInsets: UIEdgeInsets(top: environment.navigationHeight, left: 0, bottom: environment.safeInsets.bottom, right: 0),
                contentOffsetUpdated: { [weak state] top, _ in
                    state?.topContentOffset = top
                    Queue.mainQueue().justDispatch { state?.updated(transition: .immediate) }
                },
                contentOffsetWillCommit: { [weak state] target in
                    guard let scrollView = state?.scrollExternalState.scrollView else { return }
                    let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
                    // The native intro is long enough to collapse its header.
                    // On this shorter page the bottom can be inside the snap band.
                    guard bottom >= 123.0, target.pointee.y < bottom else { return }
                    if target.pointee.y < 100.0 { target.pointee = .zero }
                    else if target.pointee.y < 123.0 { target.pointee.y = 123.0 }
                }
            ), environment: { environment }, availableSize: context.availableSize, transition: context.transition)
            context.add(background.position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height / 2.0)))
            context.add(scrollContent.position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height / 2.0)).clipsToBounds(true))
            // This revision of PremiumStarComponent does not honor isVisible internally.
            // Remove the child offscreen to dispose SceneKit timers and recreate on return.
            if environment.isVisible && starIsVisible, let scrollView = state.scrollExternalState.scrollView {
                let header = star.update(
                    component: PremiumStarComponent(
                        theme: environment.theme,
                        isIntro: true,
                        isVisible: starIsVisible,
                        hasIdleAnimations: true,
                        colors: [
                            UIColor(rgb: 0x6a94ff),
                            UIColor(rgb: 0x9472fd),
                            UIColor(rgb: 0xe26bd3)
                        ]
                    ),
                    availableSize: headerSize,
                    transition: context.transition
                )

                context.addWithExternalContainer(header.position(CGPoint(x: bandCenterX, y: headerOriginY + header.size.height / 2.0)), container: scrollView)
            }
            let topEdgeEffectSize = CGSize(width: context.availableSize.width, height: environment.navigationHeight + 44.0)
            let topEdgeEffect = topEdgeEffect.update(
                component: EdgeEffectComponent(
                    color: environment.theme.list.blocksBackgroundColor,
                    blur: !UIAccessibility.isReduceTransparencyEnabled,
                    alpha: 0.75,
                    size: topEdgeEffectSize,
                    edge: .top,
                    edgeSize: 64.0
                ),
                availableSize: topEdgeEffectSize,
                transition: context.transition
            )
            context.add(topEdgeEffect
                .position(CGPoint(x: context.availableSize.width / 2.0, y: topEdgeEffectSize.height / 2.0 - 20.0))
                .opacity(max(0.0, min(1.0, (state.topContentOffset ?? 0.0) / 20.0)))
                .appear(ComponentTransition.Appear { _, view, _ in
                    view.isUserInteractionEnabled = false
                })
            )

            let titleOffset: CGFloat
            let titleScale: CGFloat
            let navigationTitleCenterY: CGFloat
            if environment.metrics.widthClass == .regular {
                navigationTitleCenterY = environment.navigationHeight - 60.0 / 2.0 + 2.0
            } else {
                navigationTitleCenterY = environment.statusBarHeight + (environment.navigationHeight - environment.statusBarHeight) / 2.0
            }
            let titleOffsetDelta = (topInset + 160.0) - navigationTitleCenterY
            let titleAlpha: CGFloat

            if let topContentOffset = state.topContentOffset {
                let topContentOffset = topContentOffset + max(0.0, min(1.0, topContentOffset / titleOffsetDelta)) * 10.0
                titleOffset = topContentOffset
                let fraction = max(0.0, min(1.0, titleOffset / titleOffsetDelta))
                titleScale = 1.0 - fraction * 0.36

                titleAlpha = 1.0
            } else {
                titleScale = 1.0
                titleOffset = 0.0
                titleAlpha = 1.0
            }

            context.addWithExternalContainer(title
                .position(CGPoint(x: bandCenterX, y: max(topInset + 160.0 - titleOffset, navigationTitleCenterY)))
                .scale(titleScale)
                .opacity(titleAlpha)
                .accessibilityTraits(.header),
                container: context.component.overNavigationContainer
            )


            return context.availableSize
        }
    }
}
public final class JerkgramLocalPremiumScreen: ViewControllerComponentContainer {
    public var onWillAppear: (() -> Void)?
    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.onWillAppear?()
    }
    public init(context: AccountContext, title: String, initial: [JerkgramLocalPremiumSection], updates: Signal<[JerkgramLocalPremiumSection], NoError>, action: @escaping (String, Bool?) -> Void) {
        let overNavigationContainer = SparseContainerView()
        super.init(component: LocalPremiumScreenComponent(overNavigationContainer: overNavigationContainer, title: title, initial: initial, updates: updates, action: action), navigationBarAppearance: .transparent, presentationMode: .default, theme: .default, updatedPresentationData: (initial: context.sharedContext.currentPresentationData.with { $0 }, signal: context.sharedContext.presentationData), baseNavigationColors: .plain)
        self._hasGlassStyle = true
        self.jerkgramSettingsSurface?.preparesInitialSettingsTheme = true
        self.navigationBar?.customOverBackgroundContentView.addSubview(overNavigationContainer)
    }
    required public init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
