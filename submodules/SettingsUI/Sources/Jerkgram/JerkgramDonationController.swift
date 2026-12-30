import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramPresentationData
import AccountContext
import ComponentFlow
import ViewControllerComponent
import SheetComponent
import ButtonComponent
import MultilineTextComponent
import BundleIconComponent
import GlassBarButtonComponent
import SegmentedControlNode
import QrCode

// Build 203 public support details. Only an external wallet chooses the amount
// and confirms the transfer. No payment or account state is held by this sheet.
enum JerkgramDonationCurrency: Int {
    case gram, usdt
    static let recipient = "UQArdzNSTkjUDwvAVR9xBqRRZeFL_jsWH866XDBSFCgU2zVo"
    static let usdtMaster = "EQCxE6mUtQJKFnGfaROTKOt1lZbDiiX1kCixRv7Nw2Id_sDs"
    var transferURL: URL {
        var components = URLComponents()
        components.scheme = "ton"
        components.host = "transfer"
        components.path = "/" + Self.recipient
        if self == .usdt {
            components.queryItems = [URLQueryItem(name: "jetton", value: Self.usdtMaster)]
        }
        return components.url!
    }

    // Telegram registers the generic ton scheme itself. These explicit external
    // targets cannot resolve to Telegram's internal WalletSendScreen.
    var externalWalletURLs: [(url: URL, universalOnly: Bool)] {
        var components = URLComponents(url: self.transferURL, resolvingAgainstBaseURL: false)!
        var result: [(url: URL, universalOnly: Bool)] = []
        for scheme in ["tonkeeper", "keeper"] {
            components.scheme = scheme
            result.append((components.url!, false))
        }
        for host in ["app.tonkeeper.com", "app.keeperwallet.com"] {
            components.scheme = "https"
            components.host = host
            components.path = "/transfer/" + Self.recipient
            result.append((components.url!, true))
        }
        return result
    }
}

private final class JerkgramDonationContentComponent: Component {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    let context: AccountContext
    let dismiss: () -> Void
    init(context: AccountContext, dismiss: @escaping () -> Void) {
        self.context = context
        self.dismiss = dismiss
    }
    static func == (lhs: JerkgramDonationContentComponent, rhs: JerkgramDonationContentComponent) -> Bool {
        return lhs.context === rhs.context
    }
    final class View: UIView {
        private let title = ComponentView<Empty>()
        private let subtitle = ComponentView<Empty>()
        private let address = ComponentView<Empty>()
        private let notice = ComponentView<Empty>()
        private let close = ComponentView<Empty>()
        private let copy = ComponentView<Empty>()
        private let open = ComponentView<Empty>()
        private let currencyIcon = ComponentView<Empty>()
        private var segment: SegmentedControlNode?
        private var qr = TransformImageNode()
        private let qrPlate = UIView()
        private let copyHaptic = HapticFeedback()
        private var walletRequest: UUID?
        private var qrModuleCount: Int?
        private var renderedCurrency: JerkgramDonationCurrency?
        private var currency = JerkgramDonationCurrency.gram
        private var copied = false
        private var missingWallet = false
        private weak var state: EmptyComponentState?

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.qrPlate.backgroundColor = .white
            self.qrPlate.isAccessibilityElement = true
            self.qrPlate.accessibilityTraits = .image
            self.qr.isUserInteractionEnabled = false
            self.addSubview(self.qrPlate)
            self.qrPlate.addSubview(self.qr.view)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(component: JerkgramDonationContentComponent, availableSize: CGSize, state: EmptyComponentState, environment: Environment<EnvironmentType>, transition: ComponentTransition) -> CGSize {
            self.state = state
            let environment = environment[EnvironmentType.self].value
            let theme = environment.theme
            let ru = JerkgramSettingsStrings(language: environment.strings.baseLanguageCode).russian
            let inset: CGFloat = 16.0
            let width = max(1.0, availableSize.width - inset * 2.0)
            let buttonInsets = ContainerViewLayout.concentricInsets(bottomInset: environment.safeInsets.bottom, innerDiameter: 52.0, sideInset: 30.0)
            func place(_ child: ComponentView<Empty>, _ content: AnyComponent<Empty>, y: CGFloat, width: CGFloat, height: CGFloat = 1000.0) -> CGFloat {
                let size = child.update(transition: transition, component: content, environment: {}, containerSize: CGSize(width: width, height: height))
                if let view = child.view {
                    let position = CGPoint(x: floor((availableSize.width - size.width) / 2.0) + size.width * 0.5, y: y + size.height * 0.5)
                    view.bounds = CGRect(origin: .zero, size: size)
                    if view.superview == nil {
                        self.addSubview(view)
                        view.center = position
                    } else {
                        transition.setPosition(view: view, position: position)
                    }
                }
                return size.height
            }
            func text(_ string: String, size: CGFloat, color: UIColor, bold: Bool = false, monospaced: Bool = false) -> AnyComponent<Empty> {
                let base: UIFont = monospaced ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular) : (bold ? Font.semibold(size) : Font.regular(size))
                return AnyComponent(MultilineTextComponent(text: .plain(NSAttributedString(string: string, font: UIFontMetrics(forTextStyle: .body).scaledFont(for: base), textColor: color)), horizontalAlignment: .center, maximumNumberOfLines: 0))
            }
            let closeBounds = CGSize(width: 44.0, height: 44.0)
            let closeButton = GlassBarButtonComponent(
                size: closeBounds,
                backgroundColor: nil,
                isDark: theme.overallDarkAppearance,
                state: .glass,
                component: AnyComponentWithIdentity(id: "close", component: AnyComponent(BundleIconComponent(
                    name: "Navigation/Close", tintColor: theme.chat.inputPanel.panelControlColor
                ))),
                action: { _ in component.dismiss() }
            )
            let closeSize = self.close.update(transition: transition, component: AnyComponent(closeButton), environment: {}, containerSize: closeBounds)
            if let view = self.close.view {
                if view.superview == nil { self.addSubview(view) }
                transition.setFrame(view: view, frame: CGRect(origin: CGPoint(x: inset, y: 16.0), size: closeSize))
                view.accessibilityLabel = ru ? "Закрыть" : "Close"
            }
            var y: CGFloat = 72.0
            y += place(self.title, text(ru ? "Поддержать Jerkgram" : "Support Jerkgram", size: 20.0, color: theme.list.itemPrimaryTextColor, bold: true), y: y, width: width)
            y += 14.0
            y += place(self.subtitle, text(ru ? "Выберите валюту в сети TON. Сумму и перевод вы подтверждаете в кошельке." : "Choose a currency on TON. Set the amount and confirm the transfer in your wallet.", size: 14.0, color: theme.list.itemSecondaryTextColor), y: y, width: width)
            y += 16.0
            let segment: SegmentedControlNode
            if let current = self.segment { segment = current } else {
                segment = SegmentedControlNode(theme: SegmentedControlTheme(theme: theme), items: [SegmentedControlItem(title: "GRAM"), SegmentedControlItem(title: "USDT")], selectedIndex: self.currency.rawValue)
                self.segment = segment
                self.addSubview(segment.view)
                segment.selectedIndexChanged = { [weak self] index in
                    guard let self, let currency = JerkgramDonationCurrency(rawValue: index) else { return }
                    guard currency != self.currency else { return }
                    self.walletRequest = nil
                    self.currency = currency
                    self.copied = false
                    self.missingWallet = false
                    self.state?.updated(transition: .immediate)
                }
            }
            segment.updateTheme(SegmentedControlTheme(theme: theme))
            let segmentSize = segment.updateLayout(.sizeToFit(maximumWidth: width, minimumWidth: min(width, 240.0), height: 32.0), transition: .immediate)
            segment.frame = CGRect(x: floor((availableSize.width - segmentSize.width) / 2.0), y: y, width: segmentSize.width, height: segmentSize.height)
            y += segmentSize.height + 16.0
            y += place(self.currencyIcon, AnyComponent(BundleIconComponent(name: self.currency == .gram ? "Wallet/TransactionGram" : "Wallet/TransactionUsdt", tintColor: theme.list.itemAccentColor)), y: y, width: 28.0, height: 28.0)
            y += 8.0
            // The QR stays interoperable; the button uses explicit external-wallet aliases.
            if self.renderedCurrency != self.currency {
                let currency = self.currency
                let payload = currency.transferURL.absoluteString
                self.renderedCurrency = currency
                self.qrModuleCount = nil
                self.qr.view.removeFromSuperview()
                self.qr = TransformImageNode()
                self.qr.isUserInteractionEnabled = false
                self.qrPlate.addSubview(self.qr.view)
                self.qr.setSignal(qrCode(string: payload, color: .black, backgroundColor: .white, icon: .none, ecl: "Q")
                |> runOn(Queue.concurrentDefaultQueue())
                |> deliverOnMainQueue
                |> beforeNext { [weak self] moduleCount, _ in
                    guard let self, self.renderedCurrency == currency else { return }
                    self.qrModuleCount = moduleCount
                    self.state?.updated(transition: .immediate)
                }
                |> map { $0.1 })
            }
            self.qrPlate.accessibilityLabel = ru ? "QR-код для поддержки проекта" : "Project support QR code"
            self.qrPlate.accessibilityValue = self.currency == .gram ? "GRAM" : "USDT"
            // WalletReceiveSheetContent's compact readable card width is 216pt.
            // Its QR uses a 6pt inset; keep at least four real QR modules clear.
            let side = min(216.0, max(1.0, availableSize.width - 104.0))
            let quietZone = min(side * 0.4, max(6.0, side * 4.0 / CGFloat((self.qrModuleCount ?? 21) + 8)))
            // QrCodeScreen.QrCodeComponent's native card corner treatment.
            self.qrPlate.layer.cornerRadius = 24.0
            self.qrPlate.clipsToBounds = true
            let qrSize = CGSize(width: side - quietZone * 2.0, height: side - quietZone * 2.0)
            self.qr.asyncLayout()(TransformImageArguments(corners: ImageCorners(), imageSize: qrSize, boundingSize: qrSize, intrinsicInsets: .zero))()
            self.qrPlate.frame = CGRect(x: floor((availableSize.width - side) / 2.0), y: y, width: side, height: side)
            self.qr.frame = CGRect(origin: CGPoint(x: quietZone, y: quietZone), size: qrSize)
            y += side + 12.0
            y += place(self.address, text(JerkgramDonationCurrency.recipient, size: 14.0, color: theme.list.itemPrimaryTextColor, monospaced: true), y: y, width: width)
            y += 12.0
            func button(_ child: ComponentView<Empty>, title: String, primary: Bool, action: @escaping () -> Void) -> CGFloat {
                let foreground = primary ? theme.list.itemCheckColors.foregroundColor : theme.list.itemAccentColor
                let background = ButtonComponent.Background(
                    style: .glass,
                    color: primary ? theme.list.itemCheckColors.fillColor : theme.list.blocksBackgroundColor,
                    foreground: foreground,
                    pressedColor: theme.list.itemAccentColor.withMultipliedAlpha(0.2)
                )
                let content = AnyComponentWithIdentity(id: title, component: text(title, size: 17.0, color: foreground, bold: true))
                let button = ButtonComponent(background: background, content: content, action: action)
                return place(child, AnyComponent(button), y: y, width: max(1.0, availableSize.width - buttonInsets.left - buttonInsets.right), height: 52.0)
            }
            y += button(self.copy, title: self.copied ? (ru ? "Адрес скопирован" : "Address copied") : (ru ? "Скопировать адрес" : "Copy address"), primary: false, action: { [weak self] in
                UIPasteboard.general.string = JerkgramDonationCurrency.recipient
                guard UIPasteboard.general.string == JerkgramDonationCurrency.recipient else { return }
                self?.copied = true
                self?.copyHaptic.success()
                self?.state?.updated(transition: .immediate)
            })
            y += 8.0
            y += button(self.open, title: ru ? "Открыть в кошельке" : "Open in wallet", primary: true, action: { [weak self] in
                guard let self, self.walletRequest == nil else { return }
                let request = UUID()
                self.walletRequest = request
                self.missingWallet = false
                self.state?.updated(transition: .immediate)
                self.openExternalWallet(self.currency.externalWalletURLs, index: 0, request: request)
            })
            if self.missingWallet {
                y += 12.0
                y += place(self.notice, text(ru ? "Не удалось открыть Tonkeeper. Скопируйте адрес или отсканируйте QR в кошельке с поддержкой TON и выбранной валюты." : "Could not open Tonkeeper. Copy the address or scan the QR in a wallet supporting TON and the selected currency.", size: 14.0, color: theme.list.itemSecondaryTextColor), y: y, width: width)
            } else { self.notice.view?.removeFromSuperview() }
            y += buttonInsets.bottom
            return CGSize(width: availableSize.width, height: y)
        }
        private func openExternalWallet(_ targets: [(url: URL, universalOnly: Bool)], index: Int, request: UUID) {
            guard self.walletRequest == request else { return }
            guard self.window != nil, UIApplication.shared.applicationState == .active else {
                self.walletRequest = nil
                return
            }
            guard index < targets.count else {
                self.walletRequest = nil
                self.missingWallet = true
                self.state?.updated(transition: .immediate)
                return
            }
            let target = targets[index]
            let options: [UIApplication.OpenExternalURLOptionsKey: Any] = target.universalOnly
                ? [.universalLinksOnly: true] : [:]
            UIApplication.shared.open(target.url, options: options, completionHandler: { [weak self] success in
                DispatchQueue.main.async {
                    guard let self, self.walletRequest == request else { return }
                    if success {
                        self.walletRequest = nil
                        self.missingWallet = false
                        self.state?.updated(transition: .immediate)
                    } else {
                        self.openExternalWallet(targets, index: index + 1, request: request)
                    }
                }
            })
        }
    }
    func makeView() -> View { View(frame: .zero) }
    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<EnvironmentType>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, state: state, environment: environment, transition: transition)
    }
}

private final class JerkgramDonationSheetComponent: Component {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment

    let context: AccountContext

    init(
        context: AccountContext
    ) {
        self.context = context
    }

    static func ==(lhs: JerkgramDonationSheetComponent, rhs: JerkgramDonationSheetComponent) -> Bool {
        if lhs.context !== rhs.context {
            return false
        }
        return true
    }

    final class View: UIView {
        private let sheet = ComponentView<(ViewControllerComponentContainer.Environment, SheetComponentEnvironment)>()
        private let sheetAnimateOut = ActionSlot<Action<Void>>()

        private var preference: Disposable?
        private var observers: [NSObjectProtocol] = []
        private weak var state: EmptyComponentState?
        private var permitsBlur = false

        deinit {
            self.preference?.dispose()
            for observer in self.observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        private func observeMaterial(context: AccountContext) {
            self.preference?.dispose()
            self.preference = (context.jerkgramGlass.settingsStyles
            |> deliverOnMainQueue).startStrict(next: { [weak self] style in
                guard let self else { return }
                let allowed = style != nil && style?.reduced == false
                guard self.permitsBlur != allowed else { return }
                self.permitsBlur = allowed
                for observer in self.observers {
                    NotificationCenter.default.removeObserver(observer)
                }
                self.observers.removeAll()
                if allowed {
                    for name in [UIAccessibility.reduceTransparencyStatusDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
                        self.observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                            self?.state?.updated(transition: .immediate)
                        })
                    }
                }
                self.state?.updated(transition: .immediate)
            })
        }

        private var component: JerkgramDonationSheetComponent?
        private var environment: EnvironmentType?

        override init(frame: CGRect) {
            super.init(frame: frame)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func update(component: JerkgramDonationSheetComponent, availableSize: CGSize, state: EmptyComponentState, environment: Environment<ViewControllerComponentContainer.Environment>, transition: ComponentTransition) -> CGSize {
            if self.component?.context !== component.context {
                self.state = nil
                self.observeMaterial(context: component.context)
            }
            self.state = state
            self.component = component

            let environment = environment[ViewControllerComponentContainer.Environment.self].value
            self.environment = environment

            let sheetEnvironment = SheetComponentEnvironment(
                metrics: environment.metrics,
                deviceMetrics: environment.deviceMetrics,
                isDisplaying: environment.isVisible,
                isCentered: environment.presentsFloatingPanels,
                hasInputHeight: !environment.inputHeight.isZero,
                regularMetricsSize: CGSize(width: 430.0, height: 900.0),
                dismiss: { [weak self] _ in
                    guard let self, let environment = self.environment else {
                        return
                    }
                    self.sheetAnimateOut.invoke(Action { _ in
                        if let controller = environment.controller() {
                            controller.dismiss(completion: nil)
                        }
                    })
                }
            )
            let _ = self.sheet.update(
                transition: transition,
                component: AnyComponent(SheetComponent(
                    content: AnyComponent(JerkgramDonationContentComponent(
                        context: component.context,
                        dismiss: { [weak self] in
                            self?.sheetAnimateOut.invoke(Action { _ in
                                if let controller = environment.controller() {
                                    controller.dismiss(completion: nil)
                                }
                            })
                        }
                    )),
                    style: .glass,
                    backgroundColor: self.permitsBlur && !UIAccessibility.isReduceTransparencyEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled
                        ? .blur(environment.theme.overallDarkAppearance ? .dark : .light)
                        : .color(environment.theme.list.modalPlainBackgroundColor),
                    animateOut: self.sheetAnimateOut
                )),
                environment: {
                    environment
                    sheetEnvironment
                },
                containerSize: availableSize
            )
            if let sheetView = self.sheet.view {
                if sheetView.superview == nil {
                    self.addSubview(sheetView)
                }
                transition.setFrame(view: sheetView, frame: CGRect(origin: CGPoint(), size: availableSize))
            }

            return availableSize
        }
    }

    func makeView() -> View {
        return View(frame: CGRect())
    }

    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<ViewControllerComponentContainer.Environment>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, state: state, environment: environment, transition: transition)
    }
}

final class JerkgramDonationController: ViewControllerComponentContainer {
    // This presentation owns its background, including when opened from settings.
    override var jerkgramSettingsSurface: JerkgramSettingsSurface? { nil }

    init(context: AccountContext) {
        super.init(context: context, component: JerkgramDonationSheetComponent(context: context), navigationBarAppearance: .none, theme: .default)
        self.statusBar.statusBarStyle = .Ignore
        self.navigationPresentation = .flatModal
        self.blocksBackgroundWhenInOverlay = true
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.view.disablesInteractiveModalDismiss = true
    }
}
