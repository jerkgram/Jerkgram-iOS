import UIKit
import AsyncDisplayKit
import Display
import TelegramCore
import PasscodeCore
import SwiftSignalKit
import TelegramPresentationData
import TelegramUIPreferences
import AccountContext
import ShareController
import ShareScreen
import LegacyUI
import PeerInfoUI
import ShareItems
import ShareItemsImpl
import SettingsUI
import PasscodeUI
import OpenSSLEncryptionProvider
import AppLock
import AppLockState
import Intents
import UniformTypeIdentifiers
import OverlayStatusController
import PresentationDataUtils
import ChatImportUI
import ZipArchive
import ActivityIndicator
import DebugSettingsUI
import ManagedFile
import TelegramUIDeclareEncodables
import TelegramUIDeclareEncodables
import TelegramAccountAuxiliaryMethods
import PeerSelectionController
import ContextMenuScreen
import NavigationBarNode
import ContextUI
import ContextControllerImpl
import AlertComponent
import ComponentFlow

private enum ShareAuthorizationError {
    case unauthorized
    case unavailable
}

// Match the widget's eight-second read budget. A timeout and a late first
// result must be serialized. No timer runs over passcode input or sending.
private func shareStartupResult<Value>(_ source: Signal<Value, NoError>, wait: Double = 8.0) -> Signal<Value, ShareAuthorizationError> {
    return source
    |> castError(ShareAuthorizationError.self)
    |> then(.fail(.unauthorized))
    |> deliverOnMainQueue
    |> timeout(wait, queue: .mainQueue(), alternate: .fail(.unavailable))
    |> take(1)
}

// Opening the temporary manager can wait on another process's file lock.
// Cancellation stops delivery, but the worker still owns its slot until the
// synchronous open returns. Repeated requests cannot queue behind a stuck open.
private let shareManagerQueue = Queue(name: "ShareExtension.OpenAccountManager")
private let openingShareManager = Atomic(value: false)

private func openShareManager<Value>(_ open: @escaping () -> Value?) -> Signal<Value, NoError> {
    return Signal { subscriber in
        guard !openingShareManager.swap(true) else {
            subscriber.putCompletion()
            return EmptyDisposable
        }
        shareManagerQueue.async {
            let result = open()
            let _ = openingShareManager.swap(false)
            if let result {
                subscriber.putNext(result)
            }
            subscriber.putCompletion()
        }
        return EmptyDisposable
    }
}

// A warm extension has one account context, logger and TempBox. Replacing
// TempBox on every invocation would clean up an earlier request's files.
private var shareStorage: (rootPath: String, isCurrent: () -> Bool)?

private func prepareShareStorage(rootPath: String, isCurrent: @escaping () -> Bool) -> Bool {
    guard isCurrent() else { return false }
    if let storage = shareStorage {
        return storage.rootPath == rootPath && storage.isCurrent()
    }
    shareStorage = (rootPath, isCurrent)
    EngineTempBox.initializeShared(basePath: rootPath, processType: "share", launchSpecificId: Int64.random(in: Int64.min ... Int64.max))
    let logsPath = rootPath + "/logs/share-logs"
    try? FileManager.default.createDirectory(atPath: logsPath, withIntermediateDirectories: true)
    Logger.setSharedLogger(Logger(rootPath: rootPath, basePath: logsPath))
    return true
}

private final class ShareControllerExtensionEnvironment: ShareControllerEnvironment {
    private let base: ShareControllerAppEnvironment
    private let accounts: [AccountContext]

    var presentationData: PresentationData {
        return self.base.presentationData
    }
    var updatedPresentationData: Signal<PresentationData, NoError> {
        return self.base.updatedPresentationData
    }
    var isMainApp: Bool {
        return false
    }
    var energyUsageSettings: EnergyUsageSettings {
        return self.base.energyUsageSettings
    }
    var mediaManager: MediaManager? {
        return self.base.mediaManager
    }

    init(sharedContext: SharedAccountContext, accounts: [AccountContext]) {
        self.base = ShareControllerAppEnvironment(sharedContext: sharedContext)
        self.accounts = accounts
    }

    func setAccountUserInterfaceInUse(id: AccountRecordId) -> Disposable {
        guard let account = self.accounts.first(where: { $0.account.id == id })?.account else {
            return EmptyDisposable
        }
        let shouldKeepConnection = account.network.shouldKeepConnection
        shouldKeepConnection.set(.single(true))
        return ActionDisposable {
            shouldKeepConnection.set(.single(false))
        }
    }

    func donateSendMessageIntent(account: ShareControllerAccountContext, peerIds: [EnginePeer.Id]) {
        self.base.donateSendMessageIntent(account: account, peerIds: peerIds)
    }
}

public struct ShareRootControllerInitializationData {
    public let appBundleId: String
    public let appBuildType: TelegramAppBuildType
    public let appGroupPath: String
    public let apiId: Int32
    public let apiHash: String
    public let languagesCategory: String
    public let encryptionParameters: (Data, Data)
    public let appVersion: String
    public let bundleData: Data?
    public let useBetaFeatures: Bool
    public let isStorageCurrent: () -> Bool
    public let makeTempContext: (AccountManager<TelegramAccountManagerTypes>, AppLockContext, TelegramApplicationBindings, InitialPresentationDataAndSettings, NetworkInitializationArguments) -> Signal<AccountContext, NoError>
    
    public init(appBundleId: String, appBuildType: TelegramAppBuildType, appGroupPath: String, apiId: Int32, apiHash: String, languagesCategory: String, encryptionParameters: (Data, Data), appVersion: String, bundleData: Data?, useBetaFeatures: Bool, isStorageCurrent: @escaping () -> Bool, makeTempContext: @escaping (AccountManager<TelegramAccountManagerTypes>, AppLockContext, TelegramApplicationBindings, InitialPresentationDataAndSettings, NetworkInitializationArguments) -> Signal<AccountContext, NoError>) {
        self.appBundleId = appBundleId
        self.appBuildType = appBuildType
        self.appGroupPath = appGroupPath
        self.apiId = apiId
        self.apiHash = apiHash
        self.languagesCategory = languagesCategory
        self.encryptionParameters = encryptionParameters
        self.appVersion = appVersion
        self.bundleData = bundleData
        self.useBetaFeatures = useBetaFeatures
        self.isStorageCurrent = isStorageCurrent
        self.makeTempContext = makeTempContext
    }
}

private func extractTextFileHeader(path: String) -> String? {
    guard let file = ManagedFile(queue: nil, path: path, mode: .read) else {
        return nil
    }
    guard let size = file.getSize() else {
        return nil
    }
    
    let limit: Int64 = 3000
    
    var data = file.readData(count: Int(min(size, limit)))
    let additionalCapacity = min(10, max(0, Int(size) - data.count))
    
    for alignment in 0 ... additionalCapacity {
        if alignment != 0 {
            data.append(file.readData(count: 1))
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        } else {
            continue
        }
    }
    return nil
}

/// The native share screen and the optional import flow finish the same
/// extension request. Consume its callback before invoking UIKit, including
/// when dismissal re-enters a completion handler synchronously.
final class ShareRequestCompletion {
    private var resolve: (() -> (() -> Void)?)?

    init(resolve: @escaping () -> (() -> Void)?) {
        self.resolve = resolve
    }

    func finish() {
        if !Thread.isMainThread {
            Queue.mainQueue().async { self.finish() }
            return
        }
        guard let resolve = self.resolve else { return }
        // Resolving an extension context can itself invoke a dismissal.
        self.resolve = nil
        guard let callback = resolve() else {
            self.resolve = resolve
            return
        }
        callback()
    }
}

public class ShareRootControllerImpl {
    private let initializationData: ShareRootControllerInitializationData
    private let getExtensionContext: () -> NSExtensionContext?
    private let completion: ShareRequestCompletion
    
    private var mainWindow: Window1?
    private var currentShareController: ShareScreen?
    private var currentPasscodeController: ViewController?
    private var isDismissed = false
    
    private let bootstrapDisposable = MetaDisposable()
    private let disposable = MetaDisposable()
    private let passcodeDisposable = MetaDisposable()
    private var observer1: AnyObject?
    private var observer2: AnyObject?
    
    private weak var navigationController: NavigationController?
    
    public var openUrl: (String) -> Void = { _ in }
    
    public init(initializationData: ShareRootControllerInitializationData, getExtensionContext: @escaping () -> NSExtensionContext?) {
        self.initializationData = initializationData
        self.getExtensionContext = getExtensionContext
        self.completion = ShareRequestCompletion(resolve: {
            guard let request = getExtensionContext() else { return nil }
            return { request.completeRequest(returningItems: nil, completionHandler: nil) }
        })
        
        defaultNavigationBarImpl = { presentationData in
            return NavigationBarNode(presentationData: presentationData)
        }
        defaultNavigationBarTransitionRenderer = { bottom, top in
            return makeNavigationBarTransitionRenderer(bottom: bottom, top: top)
        }
        makeContextControllerImpl = { context, presentationData, configuration, recognizer, gesture, workaroundUseLegacyImplementation, disableScreenshots, hideReactionPanelTail in
            return ContextControllerImpl(
                context: context,
                presentationData: presentationData,
                configuration: configuration,
                recognizer: recognizer,
                gesture: gesture,
                workaroundUseLegacyImplementation: workaroundUseLegacyImplementation,
                disableScreenshots: disableScreenshots,
                hideReactionPanelTail: hideReactionPanelTail
            )
        }
    }
    
    deinit {
        self.bootstrapDisposable.dispose()
        self.disposable.dispose()
        self.passcodeDisposable.dispose()
        if let observer = self.observer1 {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = self.observer2 {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    public func loadView() {
        telegramUIDeclareEncodables()
    }
    
    public func viewWillAppear() {
    }
    
    public func viewWillDisappear() {
        self.isDismissed = true
        self.bootstrapDisposable.dispose()
        self.disposable.dispose()
        self.passcodeDisposable.dispose()
        self.currentPasscodeController?.dismiss()
        self.currentPasscodeController = nil
    }

    private func cancelUnavailable(_ code: CocoaError.Code = .fileReadUnknown) {
        guard !self.isDismissed else { return }
        self.viewWillDisappear()
        self.getExtensionContext()?.cancelRequest(withError: CocoaError(code))
    }

    private func canPresentShare() -> Bool {
        guard !self.isDismissed else { return false }
        guard self.initializationData.isStorageCurrent() else {
            self.cancelUnavailable()
            return false
        }
        return true
    }
    
    public func viewDidLayoutSubviews(view: UIView, traitCollection: UITraitCollection) {
        if self.mainWindow == nil && !self.isDismissed {
            let mainWindow = Window1(hostView: childWindowHostView(parent: view), statusBarHost: nil)
            mainWindow.hostView.eventView.backgroundColor = UIColor.clear
            mainWindow.hostView.eventView.isHidden = false
            self.mainWindow = mainWindow
            
            let bounds = view.bounds
            
            view.addSubview(mainWindow.hostView.containerView)
            mainWindow.hostView.containerView.frame = bounds
            
            guard self.initializationData.isStorageCurrent(),
                  case let .success(rootPath) = preparedAppGroupRoot(self.initializationData.appGroupPath),
                  prepareShareStorage(rootPath: rootPath, isCurrent: self.initializationData.isStorageCurrent) else {
                self.cancelUnavailable()
                return
            }
            
            let applicationBindings = TelegramApplicationBindings(isMainApp: false, appBundleId: self.initializationData.appBundleId, appBuildType: self.initializationData.appBuildType, containerPath: self.initializationData.appGroupPath, appSpecificScheme: "tg", openUrl: { [weak self] url in
                self?.openUrl(url)
            }, openUniversalUrl: { _, completion in
                completion.completion(false)
                return
            }, canOpenUrl: { _ in
                return false
            }, getTopWindow: {
                return nil
            }, displayNotification: { _ in
                
            }, applicationInForeground: .single(false), applicationIsActive: .single(false), clearMessageNotifications: { _ in
            }, pushIdleTimerExtension: {
                return EmptyDisposable
            }, openSettings: {
            }, openAppStorePage: {
            }, openSubscriptions: {
            }, registerForNotifications: { _ in }, requestSiriAuthorization: { _ in }, siriAuthorization: { return .notDetermined }, getWindowHost: {
                return nil
            }, presentNativeController: { _ in
            }, dismissNativeController: {
            }, getAvailableAlternateIcons: {
                return []
            }, getAlternateIconName: {
                return nil
            }, requestSetAlternateIconName: { _, f in
                f(false)
            }, forceOrientation: { _ in
            })
            
            let systemUserInterfaceStyle: WindowUserInterfaceStyle
            if #available(iOSApplicationExtension 12.0, iOS 12.0, *) {
                systemUserInterfaceStyle = WindowUserInterfaceStyle(style: traitCollection.userInterfaceStyle)
            } else {
                systemUserInterfaceStyle = .light
            }
            let isStorageCurrent = self.initializationData.isStorageCurrent
            let startup = openShareManager { () -> AccountManager<TelegramAccountManagerTypes>? in
                guard isStorageCurrent() else { return nil }
                return setupAccountManagerPreservingData(basePath: rootPath + "/accounts-metadata", useCaches: false)
            }
            |> deliverOnMainQueue
            |> mapToSignal { accountManager -> Signal<(AccountManager<TelegramAccountManagerTypes>, LoggingSettings?, InitialPresentationDataAndSettings), NoError> in
                guard isStorageCurrent() else { return .complete() }
                initializeAccountManagement()
                let logging = accountManager.transaction { transaction -> LoggingSettings? in
                    transaction.getSharedData(SharedDataKeys.loggingSettings)?.get(LoggingSettings.self)
                }
                let presentation = currentPresentationDataAndSettings(accountManager: accountManager, systemUserInterfaceStyle: systemUserInterfaceStyle)
                return combineLatest(logging, presentation)
                |> map { settings, initial in (accountManager, settings, initial) }
            }
            self.bootstrapDisposable.set(shareStartupResult(startup).start(next: { [weak self] accountManager, settings, initial in
                guard let self else { return }
                self.loadAccounts(rootPath: rootPath, applicationBindings: applicationBindings, accountManager: accountManager,
                    settings: settings, initialPresentationDataAndSettings: initial)
            }, error: { [weak self] _ in self?.cancelUnavailable() }))
        }
    }

    private func loadAccounts(rootPath: String, applicationBindings: TelegramApplicationBindings,
                              accountManager: AccountManager<TelegramAccountManagerTypes>, settings: LoggingSettings?,
                              initialPresentationDataAndSettings: InitialPresentationDataAndSettings) {
        if self.canPresentShare() {
            let loggingSettings = settings ?? (self.initializationData.appBuildType == .internal
                ? LoggingSettings(logToFile: true, logToConsole: false, redactSensitiveData: true)
                : LoggingSettings.defaultSettings)
            Logger.shared.logToFile = loggingSettings.logToFile
            Logger.shared.logToConsole = loggingSettings.logToConsole
            Logger.shared.redactSensitiveData = loggingSettings.redactSensitiveData

            let presentationDataPromise = Promise<PresentationData>()
            
            let appLockContext = AppLockContextImpl(rootPath: rootPath, window: nil, rootController: nil, applicationBindings: applicationBindings, accountManager: accountManager, presentationDataSignal: presentationDataPromise.get(), lockIconInitialFrame: {
                return nil
            })
            let presentationData = initialPresentationDataAndSettings.presentationData
            presentationDataPromise.set(.single(presentationData))
            
            var immediatePeerId: EnginePeer.Id?
            #if DEBUG
            // Xcode crashes
            immediatePeerId = nil
            #else
            if #available(iOS 13.2, *), let sendMessageIntent = self.getExtensionContext()?.intent as? INSendMessageIntent {
                if let contact = sendMessageIntent.recipients?.first, let handle = contact.customIdentifier, handle.hasPrefix("tg") {
                    let string = handle.suffix(from: handle.index(handle.startIndex, offsetBy: 2))
                    if let peerId = Int64(string) {
                        immediatePeerId = EnginePeer.Id(peerId)
                    }
                }
            }
            #endif
            
            /*let account: Signal<(SharedAccountContextImpl, Account, [AccountWithInfo]), ShareAuthorizationError> = internalContext.sharedContext.accountManager.transaction { transaction -> (SharedAccountContextImpl, LoggingSettings) in
                return (internalContext.sharedContext, transaction.getSharedData(SharedDataKeys.loggingSettings)?.get(LoggingSettings.self) ?? LoggingSettings.defaultSettings)
            }
            |> castError(ShareAuthorizationError.self)
            |> mapToSignal { sharedContext, loggingSettings -> Signal<(SharedAccountContextImpl, Account, [AccountWithInfo]), ShareAuthorizationError> in
                Logger.shared.logToFile = loggingSettings.logToFile
                Logger.shared.logToConsole = loggingSettings.logToConsole
                Logger.shared.redactSensitiveData = loggingSettings.redactSensitiveData
                
                return combineLatest(sharedContext.activeAccountsWithInfo, accountManager.transaction { transaction -> (Set<AccountRecordId>, EnginePeer.Id?) in
                    let accountRecords = Set(transaction.getRecords().map { record in
                        return record.id
                    })
                    let intentsSettings = transaction.getSharedData(ApplicationSpecificSharedDataKeys.intentsSettings)?.get(IntentsSettings.self) ?? IntentsSettings.defaultSettings
                    return (accountRecords, intentsSettings.account)
                })
                |> castError(ShareAuthorizationError.self)
                |> take(1)
                |> mapToSignal { primaryAndAccounts, validAccountIdsAndIntentsAccountId -> Signal<(SharedAccountContextImpl, Account, [AccountWithInfo]), ShareAuthorizationError> in
                    var (maybePrimary, accounts) = primaryAndAccounts
                    let (validAccountIds, intentsAccountId) = validAccountIdsAndIntentsAccountId
                    for i in (0 ..< accounts.count).reversed() {
                        if !validAccountIds.contains(accounts[i].account.id) {
                            accounts.remove(at: i)
                        }
                    }
                    
                    if let _ = immediatePeerId, let intentsAccountId = intentsAccountId {
                        for account in accounts {
                            if account.peer.id == intentsAccountId {
                                maybePrimary = account.account.id
                            }
                        }
                    }
                    
                    guard let primary = maybePrimary, validAccountIds.contains(primary) else {
                        return .fail(.unauthorized)
                    }
                    
                    guard let info = accounts.first(where: { $0.account.id == primary }) else {
                        return .fail(.unauthorized)
                    }
                    
                    return .single((sharedContext, info.account, Array(accounts)))
                }
            }
            |> take(1)*/
            
            let initializationData = self.initializationData
            let isStorageCurrent = initializationData.isStorageCurrent
            
            let networkArguments = NetworkInitializationArguments(
                apiId: initializationData.apiId,
                apiHash: initializationData.apiHash,
                languagesCategory: initializationData.languagesCategory,
                appVersion: initializationData.appVersion,
                voipMaxLayer: 0,
                voipVersions: [],
                appData: .single(nil),
                externalRequestVerificationStream: .never(),
                externalRecaptchaRequestVerification: { _, _ in return .never() },
                autolockDeadine: .single(nil),
                encryptionProvider: OpenSSLEncryptionProvider(),
                deviceModelName: nil,
                useBetaFeatures: initializationData.useBetaFeatures,
                isICloudEnabled: false
            )
            
            let accountData: Signal<(ShareControllerEnvironment, ShareControllerAccountContext, [ShareControllerSwitchableAccount]), NoError> = initializationData.makeTempContext(
                accountManager, appLockContext, applicationBindings, initialPresentationDataAndSettings, networkArguments
            )
            |> mapToSignal { context in
                context.sharedContext.activeAccountContexts
                |> take(1)
                |> mapToSignal { accounts -> Signal<(ShareControllerEnvironment, ShareControllerAccountContext, [ShareControllerSwitchableAccount]), NoError> in
                    guard accounts.primary != nil, accounts.accounts.contains(where: { $0.1 === context }) else { return .complete() }
                    var primary = context
                    let contexts = accounts.accounts.map { $0.1 }
                    // A Saved Messages shortcut names its own account's user: open that account, where the
                    // peer is Saved Messages, rather than select it as a regular user in the primary one.
                    if let immediatePeerId, let context = contexts.first(where: { $0.account.peerId == immediatePeerId }) {
                        primary = context
                    }
                    let environment = ShareControllerExtensionEnvironment(sharedContext: primary.sharedContext, accounts: contexts)
                    return combineLatest(contexts.map { accountContext in
                        accountContext.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: accountContext.account.peerId))
                        |> map { peer -> ShareControllerSwitchableAccount? in
                            guard let peer else { return nil }
                            return ShareControllerSwitchableAccount(account: ShareControllerAppAccountContext(context: accountContext), peer: peer)
                        }
                    })
                    |> map { accounts in
                        return (environment, ShareControllerAppAccountContext(context: primary), accounts.compactMap { $0 })
                    }
                }
            }

            let startup = accountData
            |> mapToSignal { data -> Signal<(ShareControllerEnvironment, ShareControllerAccountContext, PostboxAccessChallengeData, [ShareControllerSwitchableAccount]), NoError> in
                let (environment, context, otherAccounts) = data
                
                let limitsConfigurationAndContentSettings = TelegramEngine.EngineData(accountPeerId: context.stateManager.accountPeerId, postbox: context.stateManager.postbox).get(
                    TelegramEngine.EngineData.Item.Configuration.Limits(),
                    TelegramEngine.EngineData.Item.Configuration.ContentSettings(),
                    TelegramEngine.EngineData.Item.Configuration.App()
                )
                
                return combineLatest(accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.presentationPasscodeSettings]), limitsConfigurationAndContentSettings, accountManager.accessChallengeData())
                |> take(1)
                |> deliverOnMainQueue
                |> map { sharedData, limitsConfigurationAndContentSettings, data -> (ShareControllerEnvironment, ShareControllerAccountContext, PostboxAccessChallengeData, [ShareControllerSwitchableAccount]) in
                    updateLegacyLocalization(strings: environment.presentationData.strings)
                    
                    return (environment, context, data.data, otherAccounts)
                }
            }
            let applicationInterface = shareStartupResult(startup)
            |> afterNext { [weak self] environment, context, accessChallengeData, otherAccounts in
                guard self?.canPresentShare() == true else { return }

                initializeLegacyComponents(application: nil, currentSizeClassGetter: { return .compact }, currentHorizontalClassGetter: { return .compact }, documentsPath: "", currentApplicationBounds: { return CGRect() }, canOpenUrl: { _ in return false}, openUrl: { _ in })
                setContextMenuControllerProvider { arguments in
                    return ContextMenuControllerImpl(arguments)
                }
                
                let displayShare: () -> Void = {
                    guard self?.canPresentShare() == true else { return }
                    var cancelImpl: (() -> Void)?
                    
                    let beginShare: () -> Void = {
                        let requestUserInteraction: ([UnpreparedShareItemContent]) -> Signal<[PreparedShareItemContent], ShareControllerError> = { content in
                            return Signal { [weak self] subscriber in
                                guard content.count == 1, let item = content.first, let self, !self.isDismissed, let window = self.mainWindow, isStorageCurrent() else {
                                    subscriber.putError(.generic)
                                    return EmptyDisposable
                                }
                                switch item {
                                    case let .contact(data):
                                        let controller = deviceContactInfoController(context: context, environment: environment, subject: .filter(peer: nil, contactId: nil, contactData: data, completion: { peer, contactData in
                                            guard let phone = contactData.basicData.phoneNumbers.first?.value, let vCardData = contactData.serializedVCard() else {
                                                subscriber.putError(.generic)
                                                return
                                            }
                                            subscriber.putNext([.media(.media(.standalone(media: TelegramMediaContact(firstName: contactData.basicData.firstName, lastName: contactData.basicData.lastName, phoneNumber: phone, peerId: nil, vCardData: vCardData))))])
                                            subscriber.putCompletion()
                                        }), completed: nil, cancelled: {
                                            cancelImpl?()
                                        })
                                        
                                        controller.presentationArguments = ViewControllerPresentationArguments(presentationAnimation: .modalSheet)
                                        window.present(controller, on: .root)
                                        break
                                }
                                return EmptyDisposable
                            } |> runOn(Queue.mainQueue())
                        }
                        
                        let sentItems: ([EnginePeer.Id], [EnginePeer.Id: Int64], [EnginePeer.Id: StarsAmount], [PreparedShareItemContent], ShareControllerAccountContext, Bool, String) -> Signal<ShareControllerExternalStatus, ShareControllerError> = { peerIds, threadIds, requireStars, contents, account, silently, additionalText in
                            guard !contents.isEmpty, isStorageCurrent() else { return .fail(.generic) }
                            return sentShareItems(accountPeerId: account.accountPeerId, postbox: account.stateManager.postbox, network: account.stateManager.network, stateManager: account.stateManager, auxiliaryMethods: makeTelegramAccountAuxiliaryMethods(uploadInBackground: nil), to: peerIds, threadIds: threadIds, requireStars: requireStars, items: contents, silently: silently, additionalText: additionalText)
                            |> mapError { _ in ShareControllerError.generic }
                            |> map { value -> ShareControllerExternalStatus in
                                return .progress(value)
                            }
                            |> then(.single(.done))
                        }
                         
                        let extensionItems = self?.getExtensionContext()?.inputItems as? [NSExtensionItem] ?? []
                        let itemCount = max(1, extensionItems.reduce(0) { $0 + ($1.attachments?.count ?? 0) })

                        guard let appContext = context as? ShareControllerAppAccountContext else { return }
                        let shareController = ShareScreen(context: appContext.context, subject: .fromExternal(itemCount, { peerIds, threadIds, requireStars, additionalText, account, silently in
                            guard isStorageCurrent() else { return .fail(.generic) }
                            if let strongSelf = self, let inputItems = strongSelf.getExtensionContext()?.inputItems, !inputItems.isEmpty, !peerIds.isEmpty {
                                guard let rawSignals = TGItemProviderSignals.itemSignals(forInputItems: inputItems), !rawSignals.isEmpty else {
                                    return .fail(.generic)
                                }
                                // A provider can offer a preview as well as a contact. Only
                                // field selection can authorize sending this contact.
                                let requiresContactConfirmation = inputItems.contains { item in
                                    (item as? NSExtensionItem)?.attachments?.contains { $0.hasItemConformingToTypeIdentifier(UTType.vCard.identifier) } == true
                                }
                                return preparedShareItems(postbox: account.stateManager.postbox, network: account.stateManager.network, to: peerIds[0], dataItems: rawSignals)
                                |> mapError { error -> ShareControllerError in
                                    switch error {
                                        case .generic:
                                            return .generic
                                        case let .fileTooBig(size):
                                            return .fileTooBig(size)
                                    }
                                }
                                |> mapToSignal { state -> Signal<ShareControllerExternalStatus, ShareControllerError> in
                                    switch state {
                                    case let .preparing(long):
                                        return .single(.preparing(long))
                                    case let .progress(value):
                                        return .single(.progress(value))
                                    case let .userInteractionRequired(value):
                                        return requestUserInteraction(value)
                                        |> mapToSignal { contents -> Signal<ShareControllerExternalStatus, ShareControllerError> in
                                            return sentItems(peerIds, threadIds, requireStars, contents, account, silently, additionalText)
                                        }
                                    case let .done(contents):
                                        guard !requiresContactConfirmation else { return .fail(.generic) }
                                        return sentItems(peerIds, threadIds, requireStars, contents, account, silently, additionalText)
                                    }
                                }
                            } else {
                                return .fail(.generic)
                            }
                        }), externalShare: false, externalConfiguration: ShareScreenExternalConfiguration(environment: environment, accounts: otherAccounts.compactMap { account in
                            guard let context = account.account as? ShareControllerAppAccountContext else { return nil }
                            return (context: context.context, peer: account.peer)
                        }, immediatePeerId: immediatePeerId))
                        shareController.presentationArguments = ViewControllerPresentationArguments(presentationAnimation: .modalSheet)
                        shareController.dismissed = {
                            //inForeground.set(false)
                            self?.completion.finish()
                        }
                        
                        func storyMedia(_ inputItems: [Any]?) -> (attachments: [NSItemProvider], hasImage: Bool)? {
                            guard let inputItems, inputItems.count == 1, let item = inputItems.first as? NSExtensionItem,
                                  let attachments = item.attachments, !attachments.isEmpty else { return nil }
                            var hasImage = false
                            for attachment in attachments {
                                guard !attachment.hasItemConformingToTypeIdentifier(UTType.vCard.identifier) else { return nil }
                                if attachment.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                                    hasImage = true
                                } else if !attachment.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                                    return nil
                                }
                            }
                            return (attachments, hasImage)
                        }
                        
                        if let media = storyMedia(self?.getExtensionContext()?.inputItems) {
                            shareController.canSendInHighQuality = media.hasImage
                            shareController.shareStory = { [weak self] in
                                guard let self else {
                                    return
                                }
                                // ShareScreen dismisses before this handoff. Its file providers
                                // may complete later, after the shared directory was replaced.
                                guard isStorageCurrent() else { return }
                                if let attachments = storyMedia(self.getExtensionContext()?.inputItems)?.attachments {
                                    let sessionId = Int64.random(in: 1000000 ..< .max)
                                    
                                    let storiesPath = rootPath + "/share/stories/\(sessionId)"
                                    let _ = try? FileManager.default.createDirectory(atPath: storiesPath, withIntermediateDirectories: true, attributes: nil)
                                    var index = 0
                                    
                                    let dispatchGroup = DispatchGroup()
                                    
                                    for attachment in attachments {
                                        let fileIndex = index
                                        if attachment.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                                            dispatchGroup.enter()
                                            attachment.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier, completionHandler: { url, _ in
                                                if let url, let imageData = try? Data(contentsOf: url), isStorageCurrent() {
                                                    let filePath = storiesPath + "/\(fileIndex).jpg"
                                                    try? FileManager.default.removeItem(atPath: filePath)
                                                    
                                                    do {
                                                        try imageData.write(to: URL(fileURLWithPath: filePath))
                                                    } catch {
                                                        print("Error: \(error)")
                                                    }
                                                }
                                                dispatchGroup.leave()
                                            })
                                        } else if attachment.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                                            dispatchGroup.enter()
                                            attachment.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier, completionHandler: { url, _ in
                                                if let url, isStorageCurrent() {
                                                    let filePath = storiesPath + "/\(fileIndex).mp4"
                                                    try? FileManager.default.removeItem(atPath: filePath)
                                                    
                                                    do {
                                                        try FileManager.default.copyItem(at: url, to: URL(fileURLWithPath: filePath))
                                                    } catch {
                                                        print("Error: \(error)")
                                                    }
                                                }
                                                dispatchGroup.leave()
                                            })
                                        }
                                        index += 1
                                    }
                                    
                                    dispatchGroup.notify(queue: .main) {
                                        guard isStorageCurrent() else { return }
                                        self.openUrl("tg://shareStory?session=\(sessionId)")
                                    }
                                }
                            }
                        }
                        /*shareController.debugAction = {
                            guard let strongSelf = self else {
                                return
                            }
                            let presentationData = environment.presentationData
                            let navigationController = NavigationController(mode: .single, theme: NavigationControllerTheme(presentationTheme: presentationData.theme))
                            strongSelf.navigationController = navigationController
                            navigationController.viewControllers = [debugController(sharedContext: context.sharedContext, context: context)]
                            strongSelf.mainWindow?.present(navigationController, on: .root)
                        }*/
                        
                        cancelImpl = { [weak shareController] in
                            let controller: ViewController? = shareController
                            controller?.dismiss(completion: { [weak self] in
                                //inForeground.set(false)
                                self?.completion.finish()
                            })
                        }
                        
                        if let strongSelf = self {
                            if let currentShareController = strongSelf.currentShareController {
                                currentShareController.dismiss()
                            }
                            if let navigationController = strongSelf.navigationController {
                                navigationController.dismiss(animated: false)
                            }
                            strongSelf.currentShareController = shareController
                            shareController.navigationPresentation = .default
                            let theme = NavigationControllerTheme(presentationTheme: environment.presentationData.theme)
                            let navigation = NavigationController(mode: .single, theme: NavigationControllerTheme(statusBar: theme.statusBar, navigationBar: theme.navigationBar, emptyAreaColor: .clear, separatorColor: theme.separatorColor, opaqueBackgroundColor: theme.opaqueBackgroundColor))
                            navigation.isOpaqueWhenInOverlay = false
                            navigation.keepsRootInPlaceUnderModals = true
                            navigation.setViewControllers([shareController], animated: false)
                            strongSelf.navigationController = navigation
                            strongSelf.mainWindow?.present(navigation, on: .root)
                        }
                    }
                    
                    // Movies and contacts can also offer a file URL. Waiting for
                    // that alternate representation can block the recipient picker.
                    guard let owner = self, let inputItems = owner.getExtensionContext()?.inputItems, inputItems.count == 1,
                          let item = inputItems.first as? NSExtensionItem, let attachments = item.attachments,
                          attachments.count == 1, let attachment = attachments.first,
                          attachment.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                          !attachment.hasItemConformingToTypeIdentifier(UTType.vCard.identifier),
                          !attachment.hasItemConformingToTypeIdentifier(UTType.movie.identifier) else {
                        beginShare()
                        return
                    }
                    guard let mainWindow = owner.mainWindow else {
                        owner.cancelUnavailable()
                        return
                    }

                    // One cancellable screen covers both a silent file provider and
                    // the later import lookup. No deadline applies to a download.
                    let presentationData = environment.presentationData
                    let navigation = NavigationController(mode: .single, theme: NavigationControllerTheme(presentationTheme: presentationData.theme))
                    let waiting = ChatImportTempController(presentationData: presentationData, cancel: { [weak current = owner, weak stack = navigation] in
                        guard let current, let stack, current.navigationController === stack,
                              stack.viewControllers.first is ChatImportTempController else { return }
                        current.cancelUnavailable(.userCancelled)
                    })
                    waiting.title = presentationData.strings.ShareMenu_ShareTo
                    navigation.viewControllers = [waiting]
                    owner.navigationController = navigation
                    mainWindow.present(navigation, on: .root)

                    typealias ImportPreview = (archive: String?, header: String, file: EngineTempBoxFile, entries: [(SSZipEntry, String, TelegramEngine.HistoryImport.MediaType)])
                    enum FileInspection {
                        static let queue = Queue(name: "ShareExtension.InspectFile")
                    }
                    let filters = context.appConfiguration.data?["history_import_filters"] as? [String: Any]
                    let cancelled = Atomic(value: false)
                    func inspect(_ url: URL?) -> ImportPreview? {
                        func stopped() -> Bool { cancelled.with { $0 } }
                        guard !stopped(), isStorageCurrent(), let url, url.isFileURL else { return nil }
                        func temporaryFile(_ name: String) -> EngineTempBoxFile? {
                            guard !stopped(), isStorageCurrent(), let file = EngineTempBox.shared.protectedTempFile(fileName: name) else { return nil }
                            #if os(iOS)
                            let directory = (file.path as NSString).deletingLastPathComponent
                            guard (try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory)) != nil else { return nil }
                            #endif
                            return file
                        }

                        var archive: String?
                        var otherEntries: [(SSZipEntry, String, TelegramEngine.HistoryImport.MediaType)] = []
                        var mainFile: EngineTempBoxFile?
                        switch url.pathExtension.lowercased() {
                        case "zip":
                            let archivePath = url.path
                            archive = archivePath
                            guard let entries = SSZipArchive.getEntriesForFile(atPath: archivePath), !stopped() else { return nil }
                            let patterns = (filters?["zip"] as? [String: Any])?["main_file_patterns"] as? [String] ?? [
                                "_chat\\.txt",
                                "KakaoTalkChats\\.txt",
                                "Talk_.*?\\.txt"
                            ]
                            let mainFileNames = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
                            var maybeMainFileName: String?
                            mainFileLoop: for entry in entries {
                                guard !stopped() else { return nil }
                                let entryFileName = entry.path.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
                                let fullRange = NSRange(entryFileName.startIndex ..< entryFileName.endIndex, in: entryFileName)
                                for expression in mainFileNames {
                                    if expression.firstMatch(in: entryFileName, options: [], range: fullRange) != nil {
                                        maybeMainFileName = entryFileName
                                        break mainFileLoop
                                    }
                                }
                            }
                            guard let mainFileName = maybeMainFileName else { return nil }
                            let photoRegex = try! NSRegularExpression(pattern: ".*?\\.jpg")
                            let videoRegex = try! NSRegularExpression(pattern: "[\\d]+-VIDEO-.*?\\.mp4")
                            let stickerRegex = try! NSRegularExpression(pattern: "[\\d]+-STICKER-.*?\\.webp")
                            let voiceRegex = try! NSRegularExpression(pattern: "[\\d]+-AUDIO-.*?\\.opus")
                            for entry in entries {
                                guard !stopped() else { return nil }
                                let entryPath = entry.path.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
                                if entryPath.isEmpty { continue }
                                if entryPath == mainFileName {
                                    guard let tempFile = temporaryFile(entryPath) else { return nil }
                                    if SSZipArchive.extractFileFromArchive(atPath: archivePath, filePath: entry.path, toPath: tempFile.path) {
                                        mainFile = tempFile
                                    }
                                } else {
                                    let entryFileName = (entryPath as NSString).lastPathComponent
                                    if !entryFileName.isEmpty {
                                        let mediaType: TelegramEngine.HistoryImport.MediaType
                                        let fullRange = NSRange(entryFileName.startIndex ..< entryFileName.endIndex, in: entryFileName)
                                        if photoRegex.firstMatch(in: entryFileName, options: [], range: fullRange) != nil {
                                            mediaType = .photo
                                        } else if videoRegex.firstMatch(in: entryFileName, options: [], range: fullRange) != nil {
                                            mediaType = .video
                                        } else if stickerRegex.firstMatch(in: entryFileName, options: [], range: fullRange) != nil {
                                            mediaType = .sticker
                                        } else if voiceRegex.firstMatch(in: entryFileName, options: [], range: fullRange) != nil {
                                            mediaType = .voice
                                        } else {
                                            mediaType = .file
                                        }
                                        otherEntries.append((entry, entryFileName, mediaType))
                                    }
                                }
                            }
                        case "txt":
                            let patterns = (filters?["txt"] as? [String: Any])?["patterns"] as? [String] ?? ["^\\[LINE\\]"]
                            guard let text = extractTextFileHeader(path: url.path), !stopped() else { return nil }
                            let fullRange = NSRange(text.startIndex ..< text.endIndex, in: text)
                            guard patterns.contains(where: { pattern in
                                (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: text, options: [], range: fullRange) != nil
                            }), let tempFile = temporaryFile("History.txt"),
                            (try? FileManager.default.copyItem(atPath: url.path, toPath: tempFile.path)) != nil else { return nil }
                            mainFile = tempFile
                        default:
                            return nil
                        }
                        guard !stopped(), let mainFile, let header = extractTextFileHeader(path: mainFile.path) else { return nil }
                        return (archive, header, mainFile, otherEntries)
                    }

                    // loadItem has no cancellation handle. Its callback holds only
                    // the subscriber, whose observers are released on disposal.
                    let inspection = Signal<URL?, NoError> { subscriber in
                        attachment.loadItem(forTypeIdentifier: UTType.fileURL.identifier, completionHandler: { result, _ in
                            subscriber.putNext(result as? URL)
                        })
                        return EmptyDisposable
                    }
                    |> take(1)
                    |> runOn(Queue.concurrentDefaultQueue())
                    |> deliverOn(FileInspection.queue)
                    |> map(inspect)
                    |> deliverOnMainQueue
                    |> afterDisposed { _ = cancelled.swap(true) }

                    // Install this subscription after startup has returned its
                    // disposable, even when startup delivered synchronously.
                    Queue.mainQueue().justDispatch { [weak current = owner, weak stack = navigation, weak progress = waiting] in
                        guard let current, current.canPresentShare() else { return }
                        current.disposable.set(inspection.start(next: { [weak current, weak stack, weak progress] preview in
                            guard let current, current.canPresentShare(), let stack, let progress,
                                  current.navigationController === stack, stack.viewControllers.first === progress else { return }
                            guard let preview, let window = current.mainWindow else {
                                beginShare()
                                return
                            }
                            progress.title = presentationData.strings.ChatImport_Title
                            current.disposable.set(attemptChatImport(
                                context: context,
                                requestCompletion: current.completion,
                                canPresent: { [weak controller = current] in controller?.canPresentShare() == true },
                                unavailable: { [weak controller = current] in controller?.cancelUnavailable() },
                                accountManager: accountManager,
                                appLockContext: appLockContext,
                                applicationBindings: applicationBindings,
                                initialPresentationDataAndSettings: initialPresentationDataAndSettings,
                                networkInitializationArguments: networkArguments,
                                presentationData: presentationData,
                                makeTempContext: initializationData.makeTempContext,
                                mainWindow: window,
                                navigationController: stack,
                                archivePathValue: preview.archive,
                                mainFileHeader: preview.header,
                                mainFile: preview.file,
                                otherEntries: preview.entries,
                                beginShare: beginShare
                            ))
                        }))
                    }
                }
                
                var requiresPasscode = accessChallengeData.isLockable
                if requiresPasscode,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))),
                   let state = try? JSONDecoder().decode(LockState.self, from: data) {
                    requiresPasscode = isAppLocked(state: state)
                }
                if !requiresPasscode {
                    displayShare()
                    return
                }

                let modalPresentation: Bool
                if #available(iOSApplicationExtension 13.0, iOS 13.0, *) {
                    modalPresentation = true
                } else {
                    modalPresentation = false
                }
                
                // Only the two metadata reads that create the controller are
                // bounded. Entering the passcode may take as long as needed.
                let passcode = passcodeEntryController(
                    accountManager: accountManager,
                    applicationBindings: applicationBindings,
                    presentationData: environment.presentationData,
                    updatedPresentationData: .single(environment.presentationData),
                    statusBarHost: nil,
                    appLockContext: appLockContext,
                    animateIn: true,
                    modalPresentation: modalPresentation,
                    completion: { [weak self] value in
                        // If a second challenge read unexpectedly returns .none,
                        // the factory calls completion(true) before emitting nil.
                        guard let self, !self.isDismissed, self.currentPasscodeController != nil else { return }
                        self.currentPasscodeController = nil
                        if value {
                            displayShare()
                        } else {
                            Queue.mainQueue().after(0.5, { [weak self] in
                                //inForeground.set(false)
                                self?.completion.finish()
                            })
                        }
                    }
                )
                self?.passcodeDisposable.set(shareStartupResult(passcode).start(next: { [weak self] controller in
                    guard let self, self.canPresentShare() else { return }
                    guard let controller else {
                        self.cancelUnavailable()
                        return
                    }
                    self.currentPasscodeController = controller
                    self.mainWindow?.present(controller, on: .root)
                }, error: { [weak self] _ in self?.cancelUnavailable() }))
            }
            
            self.disposable.set(applicationInterface.start(next: { _, _, _, _ in }, error: { [weak self] error in
                guard let strongSelf = self, strongSelf.canPresentShare() else {
                    return
                }
                if case .unavailable = error {
                    strongSelf.cancelUnavailable()
                    return
                }
                let controller = AlertScreen(title: presentationData.strings.Share_AuthTitle, text: presentationData.strings.Share_AuthDescription, actions: [
                    .init(title: presentationData.strings.Common_OK, type: .default, action: {
                        self?.cancelUnavailable(.userCancelled)
                    })
                ], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                strongSelf.mainWindow?.present(controller, on: .root)
            }, completed: {}))
        }
    }
}

private func chatImportErrorAlertScreen(presentationData: PresentationData, text: String) -> AlertScreen {
    return AlertScreen(
        content: [
            AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: text)))
        ],
        actions: [
            .init(title: presentationData.strings.Common_OK, type: .default)
        ],
        updatedPresentationData: (initial: presentationData, signal: .single(presentationData))
    )
}

private func attemptChatImport(
    context: ShareControllerAccountContext,
    requestCompletion: ShareRequestCompletion,
    canPresent: @escaping () -> Bool,
    unavailable: @escaping () -> Void,
    accountManager: AccountManager<TelegramAccountManagerTypes>,
    appLockContext: AppLockContext,
    applicationBindings: TelegramApplicationBindings,
    initialPresentationDataAndSettings: InitialPresentationDataAndSettings,
    networkInitializationArguments: NetworkInitializationArguments,
    presentationData: PresentationData,
    makeTempContext: @escaping (AccountManager<TelegramAccountManagerTypes>, AppLockContext, TelegramApplicationBindings, InitialPresentationDataAndSettings, NetworkInitializationArguments) -> Signal<AccountContext, NoError>,
    mainWindow: Window1,
    navigationController: NavigationController,
    archivePathValue: String?,
    mainFileHeader: String,
    mainFile: EngineTempBoxFile,
    otherEntries: [(SSZipEntry, String, TelegramEngine.HistoryImport.MediaType)],
    beginShare: @escaping () -> Void
) -> Disposable {
    let requestedAccount = context.accountId
    let disposables = DisposableSet()
    disposables.add(shareStartupResult(makeTempContext(
        accountManager,
        appLockContext,
        applicationBindings,
        initialPresentationDataAndSettings,
        networkInitializationArguments
    )).start(next: { [weak disposables, mainWindow] context in
        guard let disposables, canPresent() else { return }
        guard context.account.id == requestedAccount else { unavailable(); return }
        context.account.resetStateManagement()
        context.account.shouldBeServiceTaskMaster.set(.single(.now))
        
        disposables.add((TelegramEngine.HistoryImport(postbox: context.account.stateManager.postbox, network: context.account.stateManager.network).getInfo(header: mainFileHeader)
        |> deliverOnMainQueue).start(next: { [weak mainWindow] parseInfo in
            guard canPresent() else { return }
            switch parseInfo {
            case let .group(groupTitle):
                var attemptSelectionImpl: ((EnginePeer) -> Void)?
                var createNewGroupImpl: (() -> Void)?
                
                let controller = PeerSelectionControllerImpl(PeerSelectionControllerParams(context: context, filter: [.onlyGroups, .onlyManageable, .excludeDisabled, .doNotSearchMessages], hasContactSelector: false, hasGlobalSearch: false, title: presentationData.strings.ChatImport_Title, attemptSelection: { peer, _, _ in
                    attemptSelectionImpl?(peer)
                }, createNewGroup: {
                    createNewGroupImpl?()
                }, pretendPresentedInModal: true, selectForumThreads: false))
                
                controller.customDismiss = {
                    //inForeground.set(false)
                    requestCompletion.finish()
                }
                
                controller.peerSelected = { peer, _ in
                    attemptSelectionImpl?(peer)
                }
                
                controller.navigationPresentation = .default
                
                let beginWithPeer: (EnginePeer.Id) -> Void = { peerId in
                    navigationController.view.endEditing(true)
                    navigationController.pushViewController(ChatImportActivityScreen(context: context, cancel: {
                        //inForeground.set(false)
                        requestCompletion.finish()
                    }, peerId: peerId, archivePath: archivePathValue, mainEntry: mainFile, otherEntries: otherEntries))
                }
                
                attemptSelectionImpl = { peer in
                    var errorText: String?
                    if case let .channel(channel) = peer {
                        if channel.hasPermission(.changeInfo), (channel.flags.contains(.isCreator) || channel.adminRights != nil) {
                        } else {
                            errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                        }
                    } else if case let .legacyGroup(group) = peer {
                        switch group.role {
                        case .creator:
                            break
                        default:
                            errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                        }
                    } else {
                        errorText = presentationData.strings.ChatImport_SelectionErrorGroupGeneric
                    }
                    
                    if let errorText = errorText {
                        let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                        mainWindow?.present(controller, on: .root)
                    } else {
                        controller.inProgress = true
                        let _ = (context.engine.historyImport.checkPeerImport(peerId: peer.id)
                                 |> deliverOnMainQueue).start(next: { result in
                            controller.inProgress = false
                            
                            var errorText: String?
                            if case let .channel(channel) = peer {
                                if channel.hasPermission(.changeInfo), (channel.flags.contains(.isCreator) || channel.adminRights != nil) {
                                } else {
                                    errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                                }
                            } else if case let .legacyGroup(group) = peer {
                                switch group.role {
                                case .creator:
                                    break
                                default:
                                    errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                                }
                            } else if case .user = peer {
                            } else {
                                errorText = presentationData.strings.ChatImport_SelectionErrorGroupGeneric
                            }
                            
                            if let errorText = errorText {
                                let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                                mainWindow?.present(controller, on: .root)
                            } else {
                                let text: String
                                switch result {
                                case .allowed:
                                    if let groupTitle = groupTitle {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationGroupWithTitle(groupTitle, peer.debugDisplayTitle).string
                                    } else {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationGroupWithoutTitle(peer.debugDisplayTitle).string
                                    }
                                case let .alert(textValue):
                                    text = textValue
                                }
                                let controller = AlertScreen(title: presentationData.strings.ChatImport_SelectionConfirmationAlertTitle, text: text, actions: [
                                    .init(title: presentationData.strings.Common_Cancel),
                                    .init(title: presentationData.strings.ChatImport_SelectionConfirmationAlertImportAction, type: .default, action: {
                                        beginWithPeer(peer.id)
                                    })
                                ], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                                mainWindow?.present(controller, on: .root)
                            }
                        }, error: { error in
                            controller.inProgress = false
                            
                            let errorText: String
                            switch error {
                            case .generic:
                                errorText = presentationData.strings.Login_UnknownError
                            case .chatAdminRequired:
                                errorText = presentationData.strings.ChatImportActivity_ErrorNotAdmin
                            case .invalidChatType:
                                errorText = presentationData.strings.ChatImportActivity_ErrorInvalidChatType
                            case .userBlocked:
                                errorText = presentationData.strings.ChatImportActivity_ErrorUserBlocked
                            case .limitExceeded:
                                errorText = presentationData.strings.ChatImportActivity_ErrorLimitExceeded
                            case .notMutualContact:
                                errorText = presentationData.strings.ChatImport_UserErrorNotMutual
                            }
                            let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                            mainWindow?.present(controller, on: .root)
                        })
                    }
                }
                
                createNewGroupImpl = {
                    let resolvedGroupTitle: String
                    if let groupTitle = groupTitle {
                        resolvedGroupTitle = groupTitle
                    } else {
                        resolvedGroupTitle = "Group"
                    }
                    let controller = AlertScreen(configuration: AlertScreen.Configuration(actionAlignment: .vertical), title: presentationData.strings.ChatImport_CreateGroupAlertTitle, text: presentationData.strings.ChatImport_CreateGroupAlertText(resolvedGroupTitle).string, actions: [.init(title: presentationData.strings.ChatImport_CreateGroupAlertImportAction, type: .default, action: {
                        var signal: Signal<EnginePeer.Id?, NoError> = _internal_createSupergroup(postbox: context.account.stateManager.postbox, network: context.account.stateManager.network, stateManager: context.account.stateManager, title: resolvedGroupTitle, description: nil, username: nil, isForum: false, isForHistoryImport: true)
                        |> map(Optional.init)
                        |> `catch` { _ -> Signal<EnginePeer.Id?, NoError> in
                            return .single(nil)
                        }
                        
                        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                        let progressSignal = Signal<Never, NoError> { subscriber in
                            let controller = OverlayStatusController(theme: presentationData.theme, type: .loading(cancelled: nil))
                            mainWindow?.present(controller, on: .root)
                            return ActionDisposable { [weak controller] in
                                Queue.mainQueue().async() {
                                    controller?.dismiss()
                                }
                            }
                        }
                        |> runOn(Queue.mainQueue())
                        |> delay(0.15, queue: Queue.mainQueue())
                        let progressDisposable = progressSignal.start()
                        
                        signal = signal
                        |> afterDisposed {
                            Queue.mainQueue().async {
                                progressDisposable.dispose()
                            }
                        }
                        let _ = (signal
                                 |> deliverOnMainQueue).start(next: { peerId in
                            if let peerId = peerId {
                                beginWithPeer(peerId)
                            } else {
                            }
                        })
                    }), .init(title: presentationData.strings.Common_Cancel)], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                    mainWindow?.present(controller, on: .root)
                }
                
                navigationController.viewControllers = [controller]
            case let .privateChat(title):
                var attemptSelectionImpl: ((EnginePeer) -> Void)?
                let controller = context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(context: context, filter: [.onlyPrivateChats, .excludeDisabled, .doNotSearchMessages, .excludeSecretChats], hasChatListSelector: false, hasContactSelector: true, hasGlobalSearch: false, title: presentationData.strings.ChatImport_Title, attemptSelection: { peer, _, _ in
                    attemptSelectionImpl?(peer)
                }, pretendPresentedInModal: true, selectForumThreads: true))
                
                controller.customDismiss = {
                    //inForeground.set(false)
                    requestCompletion.finish()
                }
                
                controller.peerSelected = { peer, _ in
                    attemptSelectionImpl?(peer)
                }
                
                controller.navigationPresentation = .default
                
                let beginWithPeer: (EnginePeer.Id) -> Void = { peerId in
                    navigationController.view.endEditing(true)
                    navigationController.pushViewController(ChatImportActivityScreen(context: context, cancel: {
                        //inForeground.set(false)
                        requestCompletion.finish()
                    }, peerId: peerId, archivePath: archivePathValue, mainEntry: mainFile, otherEntries: otherEntries))
                }
                
                attemptSelectionImpl = { [weak controller] peer in
                    controller?.inProgress = true
                    let _ = (context.engine.historyImport.checkPeerImport(peerId: peer.id)
                             |> deliverOnMainQueue).start(next: { result in
                        controller?.inProgress = false
                        
                        let text: String
                        switch result {
                        case .allowed:
                            if let title = title {
                                text = presentationData.strings.ChatImport_SelectionConfirmationUserWithTitle(title, peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)).string
                            } else {
                                text = presentationData.strings.ChatImport_SelectionConfirmationUserWithoutTitle(peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)).string
                            }
                        case let .alert(textValue):
                            text = textValue
                        }
                        let controller = AlertScreen(title: presentationData.strings.ChatImport_SelectionConfirmationAlertTitle, text: text, actions: [
                            .init(title: presentationData.strings.Common_Cancel),
                            .init(title: presentationData.strings.ChatImport_SelectionConfirmationAlertImportAction, type: .default, action: {
                                beginWithPeer(peer.id)
                            })
                        ], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                        mainWindow?.present(controller, on: .root)
                    }, error: { error in
                        controller?.inProgress = false
                        
                        let errorText: String
                        switch error {
                        case .generic:
                            errorText = presentationData.strings.Login_UnknownError
                        case .chatAdminRequired:
                            errorText = presentationData.strings.ChatImportActivity_ErrorNotAdmin
                        case .invalidChatType:
                            errorText = presentationData.strings.ChatImportActivity_ErrorInvalidChatType
                        case .userBlocked:
                            errorText = presentationData.strings.ChatImportActivity_ErrorUserBlocked
                        case .limitExceeded:
                            errorText = presentationData.strings.ChatImportActivity_ErrorLimitExceeded
                        case .notMutualContact:
                            errorText = presentationData.strings.ChatImport_UserErrorNotMutual
                        }
                        let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                        mainWindow?.present(controller, on: .root)
                    })
                }
                
                navigationController.viewControllers = [controller]
            case let .unknown(peerTitle):
                var attemptSelectionImpl: ((EnginePeer) -> Void)?
                var createNewGroupImpl: (() -> Void)?
                let controller = context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(context: context, filter: [.excludeDisabled, .doNotSearchMessages], hasContactSelector: true, hasGlobalSearch: false, title: presentationData.strings.ChatImport_Title, attemptSelection: { peer, _, _ in
                    attemptSelectionImpl?(peer)
                }, createNewGroup: {
                    createNewGroupImpl?()
                }, pretendPresentedInModal: true, selectForumThreads: true))
                
                controller.customDismiss = {
                    //inForeground.set(false)
                    requestCompletion.finish()
                }
                
                controller.peerSelected = { peer, _ in
                    attemptSelectionImpl?(peer)
                }
                
                controller.navigationPresentation = .default
                
                let beginWithPeer: (EnginePeer.Id) -> Void = { peerId in
                    navigationController.view.endEditing(true)
                    navigationController.pushViewController(ChatImportActivityScreen(context: context, cancel: {
                        //inForeground.set(false)
                        requestCompletion.finish()
                    }, peerId: peerId, archivePath: archivePathValue, mainEntry: mainFile, otherEntries: otherEntries))
                }
                
                attemptSelectionImpl = { [weak controller] peer in
                    controller?.inProgress = true
                    let _ = (context.engine.historyImport.checkPeerImport(peerId: peer.id)
                             |> deliverOnMainQueue).start(next: { result in
                        controller?.inProgress = false
                        
                        var errorText: String?
                        if case let .channel(channel) = peer {
                            if channel.hasPermission(.changeInfo), (channel.flags.contains(.isCreator) || channel.adminRights != nil) {
                            } else {
                                errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                            }
                        } else if case let .legacyGroup(group) = peer {
                            switch group.role {
                            case .creator:
                                break
                            default:
                                errorText = presentationData.strings.ChatImport_SelectionErrorNotAdmin
                            }
                        } else if case .user = peer {
                        } else {
                            errorText = presentationData.strings.ChatImport_SelectionErrorGroupGeneric
                        }
                        
                        if let errorText = errorText {
                            let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                            mainWindow?.present(controller, on: .root)
                        } else {
                            if case .user = peer {
                                let text: String
                                switch result {
                                case .allowed:
                                    if let title = peerTitle {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationUserWithTitle(title, peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)).string
                                    } else {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationUserWithoutTitle(peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)).string
                                    }
                                case let .alert(textValue):
                                    text = textValue
                                }
                                let controller = AlertScreen(title: presentationData.strings.ChatImport_SelectionConfirmationAlertTitle, text: text, actions: [
                                    .init(title: presentationData.strings.Common_Cancel),
                                    .init(title: presentationData.strings.ChatImport_SelectionConfirmationAlertImportAction, type: .default, action: {
                                        beginWithPeer(peer.id)
                                    })
                                ], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                                mainWindow?.present(controller, on: .root)
                            } else {
                                let text: String
                                switch result {
                                case .allowed:
                                    if let groupTitle = peerTitle {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationGroupWithTitle(groupTitle, peer.debugDisplayTitle).string
                                    } else {
                                        text = presentationData.strings.ChatImport_SelectionConfirmationGroupWithoutTitle(peer.debugDisplayTitle).string
                                    }
                                case let .alert(textValue):
                                    text = textValue
                                }
                                let controller = AlertScreen(title: presentationData.strings.ChatImport_SelectionConfirmationAlertTitle, text: text, actions: [
                                    .init(title: presentationData.strings.Common_Cancel),
                                    .init(title: presentationData.strings.ChatImport_SelectionConfirmationAlertImportAction, type: .default, action: {
                                        beginWithPeer(peer.id)
                                    })
                                ], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                                mainWindow?.present(controller, on: .root)
                            }
                        }
                    }, error: { error in
                        controller?.inProgress = false
                        
                        let errorText: String
                        switch error {
                        case .generic:
                            errorText = presentationData.strings.Login_UnknownError
                        case .chatAdminRequired:
                            errorText = presentationData.strings.ChatImportActivity_ErrorNotAdmin
                        case .invalidChatType:
                            errorText = presentationData.strings.ChatImportActivity_ErrorInvalidChatType
                        case .userBlocked:
                            errorText = presentationData.strings.ChatImportActivity_ErrorUserBlocked
                        case .limitExceeded:
                            errorText = presentationData.strings.ChatImportActivity_ErrorLimitExceeded
                        case .notMutualContact:
                            errorText = presentationData.strings.ChatImport_UserErrorNotMutual
                        }
                        let controller = chatImportErrorAlertScreen(presentationData: presentationData, text: errorText)
                        mainWindow?.present(controller, on: .root)
                    })
                }
                
                createNewGroupImpl = {
                    let resolvedGroupTitle: String
                    if let groupTitle = peerTitle {
                        resolvedGroupTitle = groupTitle
                    } else {
                        resolvedGroupTitle = "Group"
                    }
                    let controller = AlertScreen(configuration: AlertScreen.Configuration(actionAlignment: .vertical), title: presentationData.strings.ChatImport_CreateGroupAlertTitle, text: presentationData.strings.ChatImport_CreateGroupAlertText(resolvedGroupTitle).string, actions: [.init(title: presentationData.strings.ChatImport_CreateGroupAlertImportAction, type: .default, action: {
                        var signal: Signal<EnginePeer.Id?, NoError> = _internal_createSupergroup(postbox: context.account.postbox, network: context.account.network, stateManager: context.account.stateManager, title: resolvedGroupTitle, description: nil, username: nil, isForum: false, isForHistoryImport: true)
                        |> map(Optional.init)
                        |> `catch` { _ -> Signal<EnginePeer.Id?, NoError> in
                            return .single(nil)
                        }
                        
                        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                        let progressSignal = Signal<Never, NoError> { subscriber in
                            let controller = OverlayStatusController(theme: presentationData.theme, type: .loading(cancelled: nil))
                            mainWindow?.present(controller, on: .root)
                            return ActionDisposable { [weak controller] in
                                Queue.mainQueue().async() {
                                    controller?.dismiss()
                                }
                            }
                        }
                        |> runOn(Queue.mainQueue())
                        |> delay(0.15, queue: Queue.mainQueue())
                        let progressDisposable = progressSignal.start()
                        
                        signal = signal
                        |> afterDisposed {
                            Queue.mainQueue().async {
                                progressDisposable.dispose()
                            }
                        }
                        let _ = (signal
                                 |> deliverOnMainQueue).start(next: { peerId in
                            if let peerId = peerId {
                                beginWithPeer(peerId)
                            } else {
                            }
                        })
                    }), .init(title: presentationData.strings.Common_Cancel)], updatedPresentationData: (initial: presentationData, signal: .single(presentationData)))
                    mainWindow?.present(controller, on: .root)
                }
                
                navigationController.viewControllers = [controller]
            }
        }, error: { _ in
            guard canPresent() else { return }
            beginShare()
        }))
    }, error: { _ in unavailable() }))
    return disposables
}

private final class ShareControllerSwitchableAccount: Equatable {
    let account: ShareControllerAccountContext
    let peer: EnginePeer

    init(account: ShareControllerAccountContext, peer: EnginePeer) {
        self.account = account
        self.peer = peer
    }

    static func ==(lhs: ShareControllerSwitchableAccount, rhs: ShareControllerSwitchableAccount) -> Bool {
        if lhs.account !== rhs.account {
            return false
        }
        if lhs.peer != rhs.peer {
            return false
        }
        return true
    }
}
