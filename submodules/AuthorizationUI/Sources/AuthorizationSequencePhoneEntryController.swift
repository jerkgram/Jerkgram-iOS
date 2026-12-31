import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import PresentationDataUtils
import ProgressNavigationButtonNode
import AccountContext
import CountrySelectionUI
import PhoneNumberFormat
import DebugSettingsUI
import MessageUI
import AuthenticationServices

private func phoneEntryGhostIcon(color: UIColor, selected: Bool) -> UIImage? {
    return generateImage(CGSize(width: 24.0, height: 24.0), rotatedContext: { size, context in
        context.clear(CGRect(origin: .zero, size: size))
        context.setLineWidth(1.45)
        context.setLineJoin(.round)
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.move(to: CGPoint(x: 3.5, y: 21.5))
        context.addLine(to: CGPoint(x: 3.5, y: 10.5))
        context.addCurve(to: CGPoint(x: 12.0, y: 2.0), control1: CGPoint(x: 3.5, y: 5.8), control2: CGPoint(x: 7.3, y: 2.0))
        context.addCurve(to: CGPoint(x: 20.5, y: 10.5), control1: CGPoint(x: 16.7, y: 2.0), control2: CGPoint(x: 20.5, y: 5.8))
        context.addLine(to: CGPoint(x: 20.5, y: 21.5))
        for index in 0 ..< 3 {
            let x = 20.5 - CGFloat(index) * 17.0 / 3.0
            context.addLine(to: CGPoint(x: x - 17.0 / 6.0, y: 19.3))
            context.addLine(to: CGPoint(x: x - 17.0 / 3.0, y: 21.5))
        }
        context.closePath()
        context.drawPath(using: selected ? .fillStroke : .stroke)
        if selected { context.setBlendMode(.clear) }
        for x: CGFloat in [7.6, 14.0] {
            context.fillEllipse(in: CGRect(x: x, y: 8.6, width: 2.4, height: 3.8))
        }
    })?.withRenderingMode(.alwaysOriginal)
}

public final class AuthorizationSequencePhoneEntryController: ViewController, MFMailComposeViewControllerDelegate, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var controllerNode: AuthorizationSequencePhoneEntryControllerNode {
        return self.displayNode as! AuthorizationSequencePhoneEntryControllerNode
    }
    
    private var validLayout: ContainerViewLayout?
    
    private let sharedContext: SharedAccountContext
    private var account: UnauthorizedAccount?
    private let apiId: Int32
    private let apiHash: String
    private let isTestingEnvironment: Bool
    private let otherAccountPhoneNumbers: ((String, AccountRecordId, Bool)?, [(String, AccountRecordId, Bool)])
    private let network: Network
    private let presentationData: PresentationData
    private let openUrl: (String) -> Void
    
    private let back: () -> Void
    
    private var currentData: (Int32, String?, String)?
        
    var codeNode: ASDisplayNode {
        return self.controllerNode.codeNode
    }
    
    var numberNode: ASDisplayNode {
        return self.controllerNode.numberNode
    }
    
    var buttonNode: ASDisplayNode {
        return self.controllerNode.buttonNode
    }
    
    public var inProgress: Bool = false {
        didSet {
            if self.inProgress { self.cancelPendingPasskey() }
            self.updateNavigationItems()
            self.controllerNode.inProgress = self.inProgress
            self.confirmationController?.inProgress = self.inProgress
        }
    }
    public var loginWithNumber: ((String, Bool) -> Void)?
    public var loginWithPasskey: ((AuthorizationPasskeyData, Bool) -> Void)?
    var accountUpdated: ((UnauthorizedAccount) -> Void)?
    
    weak var confirmationController: PhoneConfirmationController?
    
    private weak var changeNumberContext: AccountContext?
    private var changeNumberObservation: Disposable?
    private let termsDisposable = MetaDisposable()
    private let botRequest = MetaDisposable()
    private var botEntry: UUID?
    private let passkeyRequest = MetaDisposable()
    private var passkeyController: ASAuthorizationController?
    
    private let hapticFeedback = HapticFeedback()
    
    public init(sharedContext: SharedAccountContext, account: UnauthorizedAccount?, changeNumberContext: AccountContext? = nil, countriesConfiguration: CountriesConfiguration? = nil, apiId: Int32, apiHash: String, isTestingEnvironment: Bool, otherAccountPhoneNumbers: ((String, AccountRecordId, Bool)?, [(String, AccountRecordId, Bool)]), network: Network, presentationData: PresentationData, openUrl: @escaping (String) -> Void, back: @escaping () -> Void) {
        self.sharedContext = sharedContext
        self.account = account
        self.changeNumberContext = changeNumberContext
        self.apiId = apiId
        self.apiHash = apiHash
        self.isTestingEnvironment = isTestingEnvironment
        self.otherAccountPhoneNumbers = otherAccountPhoneNumbers
        self.network = network
        self.presentationData = presentationData
        self.openUrl = openUrl
        self.back = back
                
        super.init(navigationBarPresentationData: NavigationBarPresentationData(theme: AuthorizationSequenceController.navigationBarTheme(presentationData.theme), strings: NavigationBarStrings(presentationStrings: presentationData.strings)))
        
        self.supportedOrientations = ViewControllerSupportedOrientations(regularSize: .all, compactSize: .portrait)
        
        self.hasActiveInput = true
        
        self.statusBar.statusBarStyle = presentationData.theme.intro.statusBarStyle.style
        self.attemptNavigation = { _ in
            return false
        }
        self.navigationBar?.backPressed = {
            back()
        }
        
        if !otherAccountPhoneNumbers.1.isEmpty {
            self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "___close", style: .plain, target: self, action: #selector(self.cancelPressed))
        }
        
        if let countriesConfiguration {
            AuthorizationSequenceCountrySelectionController.setupCountryCodes(countries: countriesConfiguration.countries, codesByPrefix: countriesConfiguration.countriesByPrefix)
        }
    }
    
    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        self.changeNumberObservation?.dispose()
        self.termsDisposable.dispose()
        self.botRequest.dispose()
        self.passkeyRequest.dispose()
    }
    
    @objc private func cancelPressed() {
        self.back()
    }
    
    // A native bar item gives the ghost the same glass, touch target and
    // side-column placement as Close. Reuse it across keyboard layout passes.
    private var ghostItem: UIBarButtonItem?
    private var ghostSelection: Bool?

    private func updateNavigationItems() {
        guard self.isNodeLoaded else { return }
        let selection = self.controllerNode.ghostModeSelection
        if self.ghostItem == nil || self.ghostSelection != selection {
            self.ghostSelection = selection
            let strings = self.presentationData.strings.jerkgram
            let theme = self.presentationData.theme
            let color = selection == true ? theme.list.itemAccentColor : theme.list.itemPrimaryTextColor
            let icon = phoneEntryGhostIcon(color: selection == nil ? color.withAlphaComponent(0.45) : color, selected: selection == true)
            let item = UIBarButtonItem(image: icon, style: .plain, target: self, action: #selector(self.ghostPressed))
            item.accessibilityIdentifier = "Auth.PhoneEntry.GhostModeButton"
            item.accessibilityLabel = selection.map { strings.authGhostModeLabel(enabled: $0) } ?? strings.ghostMode
            item.accessibilityHint = selection == nil ? nil : strings.authGhostModeHint
            item.requiresOwnSection = true
            item.staysInRow = true
            self.ghostItem = item
        }
        guard let ghost = self.ghostItem else { return }
        ghost.isEnabled = selection != nil && !self.inProgress
        var items: [UIBarButtonItem] = []
        if self.controllerNode.usesNavigationNext {
            if self.inProgress {
                items.append(UIBarButtonItem(customDisplayNode: ProgressNavigationButtonNode(color: self.presentationData.theme.rootController.navigationBar.accentTextColor)))
            } else {
                items.append(UIBarButtonItem(title: self.presentationData.strings.Common_Next, style: .done, target: self, action: #selector(self.nextPressed)))
            }
        }
        items.append(ghost)
        if self.navigationItem.rightBarButtonItems != items {
            self.navigationItem.setRightBarButtonItems(items, animated: false)
        }
    }

    @objc private func ghostPressed() {
        guard !self.inProgress, self.botEntry == nil, self.confirmationController == nil else { return }
        self.controllerNode.toggleGhostMode()
        self.updateNavigationItems()
    }

    public func updateData(countryCode: Int32, countryName: String?, number: String) {
        self.currentData = (countryCode, countryName, number)
        if self.isNodeLoaded {
            self.controllerNode.codeAndNumber = (countryCode, countryName, number)
        }
    }
    
    private var shouldAnimateIn = false
    private var transitionInArguments: (buttonFrame: CGRect, buttonTitle: String, animationSnapshot: UIView, textSnapshot: UIView)?
    
    func animateWithSplashController(_ controller: AuthorizationSequenceSplashController) {
        self.shouldAnimateIn = true
        
        if let animationSnapshot = controller.animationSnapshot, let textSnapshot = controller.textSnaphot {
            self.transitionInArguments = (controller.buttonFrame, controller.buttonTitle, animationSnapshot, textSnapshot)
        }
    }
    
    override public func loadDisplayNode() {
        self.displayNode = AuthorizationSequencePhoneEntryControllerNode(sharedContext: self.sharedContext, account: self.account, strings: self.presentationData.strings, theme: self.presentationData.theme, debugAction: { [weak self] in
            guard let strongSelf = self else {
                return
            }
            strongSelf.view.endEditing(true)
            self?.present(debugController(sharedContext: strongSelf.sharedContext, context: nil, modal: true), in: .window(.root), with: ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
        }, hasOtherAccounts: self.otherAccountPhoneNumbers.0 != nil)
        if self.account == nil, let context = self.changeNumberContext {
            let node = self.controllerNode
            self.changeNumberObservation = (self.sharedContext.activeAccountContexts
            |> map { [weak context] accounts -> Account? in
                guard let account = context?.account, accounts.primary?.account === account,
                      accounts.accounts.contains(where: { $0.1.account === account }) else { return nil }
                return account
            }
            |> deliverOnMainQueue).start(next: { [weak self, weak node] account in
                node?.changeNumberAccount = account
                self?.updateNavigationItems()
            })
        }
        self.controllerNode.loginAsBot = { [weak self] in self?.openBotEntry() }
        self.controllerNode.accountUpdated = { [weak self] account in
            guard let strongSelf = self else {
                return
            }
            strongSelf.cancelPendingPasskey()
            strongSelf.account = account
            strongSelf.updateNavigationItems()
            strongSelf.accountUpdated?(account)
        }
        self.controllerNode.retryPasskey = { [weak self] in
            guard let self else {
                return
            }
            self.loadAndPresentPasskey(force: true)
        }
        
        if let (code, name, number) = self.currentData {
            self.controllerNode.codeAndNumber = (code, name, number)
        }
        self.displayNodeDidLoad()
        
        self.controllerNode.view.disableAutomaticKeyboardHandling = [.forward, .backward]
        
        self.controllerNode.selectCountryCode = { [weak self] in
            if let strongSelf = self {
                let controller = AuthorizationSequenceCountrySelectionController(strings: strongSelf.presentationData.strings, theme: strongSelf.presentationData.theme, glass: true)
                controller.completeWithCountryCode = { code, name in
                    if let strongSelf = self, let currentData = strongSelf.currentData {
                        strongSelf.updateData(countryCode: Int32(code), countryName: name, number: currentData.2)
                        strongSelf.activateInitialInput()
                    }
                }
                controller.dismissed = { 
                    self?.activateInitialInput()
                }
                strongSelf.push(controller)
            }
        }
        self.controllerNode.checkPhone = { [weak self] in
            self?.nextPressed()
        }
        
        if let account = self.account {
            loadServerCountryCodes(accountManager: sharedContext.accountManager, engine: TelegramEngineUnauthorized(account: account), completion: { [weak self] in
                if let strongSelf = self {
                    strongSelf.controllerNode.updateCountryCode()
                }
            })
        } else {
            self.controllerNode.updateCountryCode()
        }
        
        self.loadAndPresentPasskey(force: false)
    }
    
    private func openBotEntry() {
        guard let account = self.account, self.botEntry == nil, self.confirmationController == nil, !self.inProgress else { return }
        let ticket = UUID()
        self.botEntry = ticket
        self.cancelPendingPasskey()
        self.view.endEditing(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.botEntry == ticket else { return }
            guard self.account === account, !self.inProgress, self.viewIfLoaded?.window != nil,
                  (self.navigationController as? NavigationController)?.topViewController === self else {
                self.botEntry = nil
                return
            }
            let entry = AuthorizationSequencePasswordEntryController(sharedContext: self.sharedContext,
                presentationData: self.presentationData, kind: .bot, back: { [weak self] in
                    guard let self, self.botEntry == ticket else { return }
                    self.botEntry = nil
                    self.botRequest.set(nil)
                    self.navigationController?.popViewController(animated: true)
                })
            entry.loginWithPassword = { [weak self, weak entry] input in
                guard let self, let entry, !entry.inProgress, self.botEntry == ticket,
                      let account = self.account else { return }
                let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { entry.passwordIsInvalid(); return }
                entry.inProgress = true
                let active = self.sharedContext.activeAccountContexts
                |> map { value -> Set<Int64> in
                    Set(value.accounts.compactMap { _, context, _ -> Int64? in
                        guard context.account.testingEnvironment == account.testingEnvironment else { return nil }
                        return context.account.peerId.id._internalGetInt64Value()
                    })
                }
                let request = jerkgramSignInBot(accountManager: self.sharedContext.accountManager, account: account,
                    apiId: self.apiId, apiHash: self.apiHash, token: token, active: active,
                    accountUpdated: { [weak self, weak account] next in
                        guard let self, let account, self.account === account else { return }
                        self.controllerNode.replaceLoginAccount(next)
                    })
                self.botRequest.set((request |> deliverOnMainQueue).start(error: { [weak self, weak entry] error in
                    guard let self, self.botEntry == ticket, let entry else { return }
                    entry.inProgress = false
                    let strings = self.presentationData.strings
                    let text: String
                    switch error {
                    case .invalidToken:
                        entry.passwordIsInvalid()
                        text = strings.jerkgram.botInvalidToken
                    case .alreadyAdded: text = strings.jerkgram.botAlreadyAdded
                    case .floodWait: text = strings.jerkgram.botFloodWait
                    case .apiIdInvalid: text = strings.jerkgram.botApiIdInvalid
                    case .botMethodInvalid: text = strings.jerkgram.botMethodInvalid
                    case .signUpRequired: text = strings.jerkgram.botSignUpRequired
                    case let .rpc(code): text = strings.jerkgram.botRpcRejected(code)
                    case .unavailable: text = strings.jerkgram.botGenericLoginError
                    }
                    entry.present(textAlertController(sharedContext: self.sharedContext, title: strings.jerkgram.botLoginTitle,
                        text: text, actions: [TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})]), in: .window(.root))
                }, completed: { [weak entry] in
                    entry?.inProgress = false
                }))
            }
            self.push(entry)
        }
    }

    // A round trip through another form can leave us with the same account
    // and no active bot entry. Cancel the challenge and reject late callbacks
    // from the previous system sheet even in that case.
    private func cancelPendingPasskey() {
        self.passkeyRequest.set(nil)
        let controller = self.passkeyController
        self.passkeyController = nil
        if #available(iOS 16.0, *) {
            controller?.cancel()
        }
    }

    private func loadAndPresentPasskey(force: Bool) {
        guard self.botEntry == nil, !self.inProgress, let account = self.account else { return }
        if #available(iOS 16.0, *) {
            self.cancelPendingPasskey()
            let pending = MetaDisposable()
            self.passkeyRequest.set(pending)
            let engine = TelegramEngineUnauthorized(account: account)
            let request = engine.auth.requestPasskeyLoginData(apiId: self.apiId, apiHash: self.apiHash)
            |> take(1)
            |> deliverOnMainQueue
            pending.set(request.start(next: { [weak self, weak account] passkeyDataString in
                guard let self, let account, self.account === account, self.botEntry == nil, !self.inProgress,
                      let passkeyDataString, let passkeyData = passkeyDataString.data(using: .utf8) else { return }

                let decodeBase64: (String) -> Data? = { string in
                    var string = string.replacingOccurrences(of: "-", with: "+")
                        .replacingOccurrences(of: "_", with: "/")
                    while string.count % 4 != 0 {
                        string.append("=")
                    }
                    return Data(base64Encoded: string)
                }
                
                guard let params = try? JSONSerialization.jsonObject(with: passkeyData) as? [String: Any] else {
                    return
                }
                guard let pkDict = params["publicKey"] as? [String: Any] else {
                    return
                }
                guard let relyingPartyIdentifier = pkDict["rpId"] as? String else {
                    return
                }
                guard let challengeBase64 = pkDict["challenge"] as? String else {
                    return
                }
                guard let challengeData = decodeBase64(challengeBase64) else {
                    return
                }
                
                let platformProvider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingPartyIdentifier)
                let platformKeyRequest = platformProvider.createCredentialAssertionRequest(challenge: challengeData)
                let authController = ASAuthorizationController(authorizationRequests: [platformKeyRequest])
                self.passkeyController = authController
                authController.delegate = self
                authController.presentationContextProvider = self
                if force {
                    authController.performRequests()
                } else {
                    authController.performRequests(options: [.preferImmediatelyAvailableCredentials])
                }
            }))
        }
    }
    
    public func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        Task { @MainActor [weak self] in
            guard let self, self.passkeyController === controller else { return }
            self.passkeyController = nil
            guard self.botEntry == nil, !self.inProgress, let account = self.account else { return }
            
            let encodeBase64URL: (Data) -> String = { data in
                var string = data.base64EncodedString()
                string = string
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                string = string.replacingOccurrences(of: "=", with: "")
                return string
            }
            
            if #available(iOS 17.0, *) {
                if let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
                    guard let clientData = String(data: credential.rawClientDataJSON, encoding: .utf8) else {
                        return
                    }
                    guard let userHandle = String(data: credential.userID, encoding: .utf8) else {
                        return
                    }
                    let passkey = AuthorizationPasskeyData(
                        id: encodeBase64URL(credential.credentialID),
                        clientData: clientData,
                        authenticatorData: credential.rawAuthenticatorData,
                        signature: credential.signature,
                        userHandle: userHandle
                    )
                    self.loginWithPasskey?(passkey, self.controllerNode.syncContacts)
                    
                    /*if let clientData = String(data: credential.rawClientDataJSON, encoding: .utf8), let attestationObject = credential.rawAttestationObject {
                        let passkey = await component.context.engine.auth.requestCreatePasskey(id: encodeBase64URL(credential.credentialID), clientData: clientData, attestationObject: attestationObject).get()
                        if let passkey {
                            if self.passkeysData == nil {
                                self.passkeysData = []
                                self.passkeysData?.insert(passkey, at: 0)
                            }
                            self.state?.updated(transition: .immediate)
                        }
                    }*/
                    let _ = account
                    let _ = credential
                }
            }
        }
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        guard self.passkeyController === controller else { return }
        self.passkeyController = nil
        guard self.botEntry == nil else { return }
        if (error as NSError).domain == "com.apple.AuthenticationServices.AuthorizationError" && (error as NSError).code == 1001 {
            self.controllerNode.updateDisplayPasskeyLoginOption()
            if let validLayout = self.validLayout {
                self.containerLayoutUpdated(validLayout, transition: .immediate)
            }
        }
    }
    
    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        guard let windowScene = self.view.window?.windowScene else {
            preconditionFailure()
        }
        return ASPresentationAnchor(windowScene: windowScene)
    }
    
    public func updateCountryCode() {
        self.controllerNode.updateCountryCode()
    }
    
    private func activateInitialInput() {
        guard self.otherAccountPhoneNumbers.0 == nil, self.otherAccountPhoneNumbers.1.isEmpty else { return }
        self.controllerNode.activateInput()
    }

    private var animatingIn = false
    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.botEntry = nil
        self.botRequest.set(nil)
        self.updateNavigationItems()

        if self.shouldAnimateIn {
            self.animatingIn = true
            if let (buttonFrame, buttonTitle, animationSnapshot, textSnapshot) = self.transitionInArguments {
                self.controllerNode.willAnimateIn(buttonFrame: buttonFrame, buttonTitle: buttonTitle, animationSnapshot: animationSnapshot, textSnapshot: textSnapshot)
            }
            Queue.mainQueue().justDispatch {
                self.activateInitialInput()
            }
        } else {
            self.activateInitialInput()
        }
    }
    
    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        
        if self.animatingIn {
            // A hardware keyboard may never send a positive input height.
            if let layout = self.validLayout {
                self.controllerNode.containerLayoutUpdated(layout, navigationBarHeight: self.navigationLayout(layout: layout).navigationFrame.maxY, transition: .immediate)
            }
            self.completeSplashTransition()
        } else {
            self.activateInitialInput()
        }
    }
    
    override public func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        
        if let confirmationController = self.confirmationController {
            confirmationController.transitionOut()
        }
    }
    
    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        
        let hadLayout = self.validLayout != nil
        let usedNavigationNext = self.controllerNode.usesNavigationNext
        self.validLayout = layout
        self.controllerNode.containerLayoutUpdated(layout, navigationBarHeight: self.navigationLayout(layout: layout).navigationFrame.maxY, transition: transition)
        if !hadLayout || usedNavigationNext != self.controllerNode.usesNavigationNext {
            self.updateNavigationItems()
        }
        if (layout.inputHeight ?? 0.0) > 0.0 {
            self.completeSplashTransition()
        }
    }

    private func completeSplashTransition() {
        guard self.shouldAnimateIn, self.animatingIn else { return }
        self.shouldAnimateIn = false
        self.animatingIn = false
        if let (buttonFrame, buttonTitle, animationSnapshot, textSnapshot) = self.transitionInArguments {
            self.transitionInArguments = nil
            self.controllerNode.animateIn(buttonFrame: buttonFrame, buttonTitle: buttonTitle, animationSnapshot: animationSnapshot, textSnapshot: textSnapshot)
        }
    }

    public func dismissConfirmation() {
        self.confirmationController?.dismissAnimated()
        self.confirmationController = nil
    }
    
    @objc func nextPressed() {
        guard self.confirmationController == nil, !self.inProgress, self.botEntry == nil else {
            return
        }
        let (_, _, number) = self.controllerNode.codeAndNumber
        if !number.isEmpty {
            let logInNumber = cleanPhoneNumber(self.controllerNode.currentNumber, removePlus: true)
            var existing: (String, AccountRecordId)?
            for (number, id, isTestingEnvironment) in self.otherAccountPhoneNumbers.1 {
                if isTestingEnvironment == self.isTestingEnvironment && cleanPhoneNumber(number, removePlus: true) == logInNumber {
                    existing = (number, id)
                }
            }
            
            if let (_, id) = existing {
                var actions: [TextAlertAction] = []
                if let (current, _, _) = self.otherAccountPhoneNumbers.0, logInNumber != cleanPhoneNumber(current, removePlus: true) {
                    actions.append(TextAlertAction(type: .genericAction, title: self.presentationData.strings.Login_PhoneNumberAlreadyAuthorizedSwitch, action: { [weak self] in
                        self?.sharedContext.switchToAccount(id: id, fromSettingsController: nil, withChatListController: nil)
                        self?.back()
                    }))
                }
                actions.append(TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Common_OK, action: {}))
                self.present(textAlertController(sharedContext: self.sharedContext, title: nil, text: self.presentationData.strings.Login_PhoneNumberAlreadyAuthorized, actions: actions), in: .window(.root))
            } else {
                if let validLayout = self.validLayout, validLayout.size.width > 320.0 {
                    let (code, formattedNumber) = self.controllerNode.formattedCodeAndNumber

                    let confirmationController = PhoneConfirmationController(theme: self.presentationData.theme, strings: self.presentationData.strings, code: code, number: formattedNumber, sourceController: self)
                    confirmationController.proceed = { [weak self] in
                        if let strongSelf = self {
                            strongSelf.loginWithNumber?(strongSelf.controllerNode.currentNumber, strongSelf.controllerNode.syncContacts)
                        }
                    }
                    (self.navigationController as? NavigationController)?.presentOverlay(controller: confirmationController, inGlobal: true, blockInteraction: true)
                    self.confirmationController = confirmationController
                } else {
                    var actions: [TextAlertAction] = []
                    actions.append(TextAlertAction(type: .genericAction, title: self.presentationData.strings.Login_Edit, action: {}))
                    actions.append(TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Login_Yes, action: { [weak self] in
                        if let strongSelf = self {
                            strongSelf.loginWithNumber?(strongSelf.controllerNode.currentNumber, strongSelf.controllerNode.syncContacts)
                        }
                    }))
                    self.present(textAlertController(sharedContext: self.sharedContext, title: logInNumber, text: self.presentationData.strings.Login_PhoneNumberConfirmation, actions: actions), in: .window(.root))
                }
            }
        } else {
            self.hapticFeedback.error()
            self.controllerNode.animateError()
        }
    }
    
    public func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        controller.dismiss(animated: true, completion: nil)
    }
}
