import UIKit
import PasscodeCore
import TelegramUI
import BuildConfig
import ShareExtensionContext
import SwiftSignalKit
import TelegramCore

@objc(ShareRootController)
class ShareRootController: UIViewController {
    private var impl: ShareRootControllerImpl?
    private var returnedFailure = false
    
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        
        self.modalPresentationStyle = .fullScreen
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        super.loadView()
        
        if self.impl == nil {
            guard let appBundleIdentifier = Bundle.main.bundleIdentifier,
                  let lastDotRange = appBundleIdentifier.range(of: ".", options: [.backwards]),
                  lastDotRange.lowerBound > appBundleIdentifier.startIndex else {
                self.showStorageUnavailable(.unavailable)
                return
            }
            
            let baseAppBundleId = String(appBundleIdentifier[..<lastDotRange.lowerBound])
            
            let buildConfig = BuildConfig(baseAppBundleId: baseAppBundleId)
            
            let languagesCategory = "ios"
            
            let appGroupName = jerkgramResolvedApplicationGroupIdentifier(fallback: "group.\(baseAppBundleId)")
            do {
                try PasscodeEnvironment.shared.configure(PasscodeConfiguration(appGroupIdentifier: appGroupName, processRole: .appExtension, keychainScope: appGroupName == "group.\(baseAppBundleId)" ? nil : baseAppBundleId))
            } catch {
                self.showStorageUnavailable(.unavailable)
                return
            }
            let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)
            
            guard let appGroupUrl = maybeAppGroupUrl else {
                self.showStorageUnavailable(.missingGroup)
                return
            }
            
            guard let isStorageCurrent = JerkgramGroupStorage.shareAccess(application: baseAppBundleId,
                      group: appGroupName, system: appGroupUrl) else {
                self.showStorageUnavailable(.noSharedAccess)
                return
            }
            guard case let .success(rootPath) = preparedAppGroupRoot(appGroupUrl.path),
                  let deviceSpecificEncryptionParameters = BuildConfig.existingDeviceSpecificEncryptionParameters(rootPath),
                  let key = EngineValueBoxEncryptionParameters.Key(data: deviceSpecificEncryptionParameters.key),
                  let salt = EngineValueBoxEncryptionParameters.Salt(data: deviceSpecificEncryptionParameters.salt),
                  isStorageCurrent() else {
                self.showStorageUnavailable(.unavailable)
                return
            }
            let encryptionParameters: (Data, Data) = (deviceSpecificEncryptionParameters.key, deviceSpecificEncryptionParameters.salt)
            
            let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
            
            self.impl = ShareRootControllerImpl(initializationData: ShareRootControllerInitializationData(appBundleId: baseAppBundleId, appBuildType: buildConfig.isAppStoreBuild ? .public : .internal, appGroupPath: appGroupUrl.path, apiId: buildConfig.apiId, apiHash: buildConfig.apiHash, languagesCategory: languagesCategory, encryptionParameters: encryptionParameters, appVersion: appVersion, bundleData: buildConfig.bundleData(withAppToken: nil, tokenType: nil, tokenEnvironment: nil, signatureDict: nil), useBetaFeatures: !buildConfig.isAppStoreBuild, isStorageCurrent: isStorageCurrent, makeTempContext: { accountManager, appLockContext, applicationBindings, InitialPresentationDataAndSettings, networkArguments in
                return makeTempContext(
                    sharedContainerPath: appGroupUrl.path,
                    rootPath: rootPath,
                    appGroupPath: appGroupUrl.path,
                    isStorageCurrent: isStorageCurrent,
                    accountManager: accountManager,
                    appLockContext: appLockContext,
                    encryptionParameters: EngineValueBoxEncryptionParameters(
                        forceEncryptionIfNoSet: false,
                        key: key,
                        salt: salt
                    ),
                    applicationBindings: applicationBindings,
                    initialPresentationDataAndSettings: InitialPresentationDataAndSettings,
                    networkArguments: networkArguments,
                    buildConfig: buildConfig
                )
            }), getExtensionContext: { [weak self] in
                return self?.extensionContext
            })
            
            self.impl?.openUrl = { [weak self] url in
                guard let self, let url = URL(string: url) else {
                    return
                }
                let _ = self.openURL(url)
            }
        }
        
        self.impl?.loadView()
    }
    
    private enum StorageNotice {
        case missingGroup
        case noSharedAccess
        case unavailable

        func text(for language: String) -> String {
            let ru = language.prefix(while: { $0 != "-" && $0 != "_" }).lowercased() == "ru"
            switch self {
            case .missingGroup:
                return ru
                    ? "Для «Поделиться» приложение Jerkgram и его расширение должны быть подписаны с доступом к одной группе App Groups. Данные не сброшены."
                    : "To use Share, sign Jerkgram and its extension with access to the same App Group. Your data was not reset."
            case .noSharedAccess:
                return ru
                    ? "Расширение не видит чаты. Откройте Jerkgram на разблокированном устройстве и повторите попытку. Для «Поделиться» приложению и расширению нужно общее хранилище (App Group)."
                    : "The extension can’t access your chats. Open Jerkgram on your unlocked device and try again. To share, the app and extension must use the same App Group for storage."
            case .unavailable:
                return ru
                    ? "Не удалось открыть чаты. Откройте Jerkgram на разблокированном устройстве и повторите попытку. Данные не сброшены."
                    : "Couldn’t open your chats. Open Jerkgram on your unlocked device and try again. Your data was not reset."
            }
        }
    }

    private func showStorageUnavailable(_ reason: StorageNotice) {
        guard let root = self.viewIfLoaded else { return }
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.text = reason.text(for: Locale.preferredLanguages.first ?? "en")
        label.translatesAutoresizingMaskIntoConstraints = false
        root.backgroundColor = .systemBackground
        root.addSubview(scroll)
        scroll.addSubview(label)
        let close = UIButton(type: .close)
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(self, action: #selector(self.cancelUnavailableShare(_:)), for: .touchUpInside)
        root.addSubview(close)
        let guide = root.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24.0),
            scroll.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24.0),
            close.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8.0),
            close.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12.0),
            close.widthAnchor.constraint(equalToConstant: 44.0),
            close.heightAnchor.constraint(equalToConstant: 44.0),
            scroll.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 8.0),
            scroll.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12.0),
            label.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            label.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            label.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            label.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            label.heightAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.heightAnchor)
        ])
    }

    @objc private func cancelUnavailableShare(_ sender: UIButton) {
        guard self.impl == nil, !self.returnedFailure, let context = self.extensionContext else { return }
        self.returnedFailure = true
        sender.isEnabled = false
        context.cancelRequest(withError: CocoaError(.userCancelled))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.impl?.viewWillAppear()
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.impl?.viewWillDisappear()
    }
    
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.impl?.viewWillDisappear()
    }
    
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        self.impl?.viewDidLayoutSubviews(view: self.view, traitCollection: self.traitCollection)
    }
    
    @objc func openURL(_ url: URL) -> Bool {
        var responder: UIResponder? = self
        while responder != nil {
            if let application = responder as? UIApplication {
                if #available(iOS 18.0, *) {
                    application.open(url, options: [:], completionHandler: nil)
                    return true
                } else {
                    return application.perform(#selector(openURL(_:)), with: url) != nil
                }
            }
            responder = responder?.next
        }
        return false
    }
}
