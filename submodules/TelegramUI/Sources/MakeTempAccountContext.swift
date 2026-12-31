import Foundation
import SwiftSignalKit
import TelegramCore
import AccountContext
import BuildConfig
import TelegramPresentationData

private var sharedTempContext: SharedAccountContextImpl?

public func makeTempContext(
    sharedContainerPath: String,
    rootPath: String,
    appGroupPath: String,
    isStorageCurrent: @escaping () -> Bool,
    accountManager: AccountManager<TelegramAccountManagerTypes>,
    appLockContext: AppLockContext,
    encryptionParameters: EngineValueBoxEncryptionParameters,
    applicationBindings: TelegramApplicationBindings,
    initialPresentationDataAndSettings: InitialPresentationDataAndSettings,
    networkArguments: NetworkInitializationArguments,
    buildConfig: BuildConfig
) -> Signal<AccountContext, NoError> {
    // The extension can be reused after a login, logout or account switch.
    // Only the request's newly opened manager identifies the current accounts.
    guard sharedContainerPath == appGroupPath, applicationBindings.containerPath == appGroupPath,
          rootPathForBasePath(appGroupPath) == rootPath, accountManager.basePath == rootPath + "/accounts-metadata" else {
        return .complete()
    }
    return accountManager.accountRecords()
    |> take(1)
    |> deliverOnMainQueue
    |> mapToSignal { records -> Signal<AccountContext, NoError> in
        guard isStorageCurrent() else { return .complete() }
        if let cached = sharedTempContext, cached.basePath != rootPath || cached.sharedContainerPath != sharedContainerPath {
            return .complete()
        }
        var environments: [AccountRecordId: Bool] = [:]
        recordsLoop: for record in records.records {
            var testing = false
            for attribute in record.attributes {
                if case .loggedOut = attribute { continue recordsLoop }
                if case let .environment(value) = attribute, case .test = value.environment { testing = true }
            }
            environments[record.id] = testing
        }
        guard !environments.isEmpty else { return .complete() }
        let currentId = records.currentRecord?.id
        // SharedAccountContextImpl is process-wide. Never construct a second
        // instance to work around an incompatible cached account list.
        let sharedContext = sharedTempContext ?? SharedAccountContextImpl(
            mainWindow: nil,
            sharedContainerPath: sharedContainerPath,
            basePath: rootPath,
            encryptionParameters: encryptionParameters,
            accountManager: accountManager,
            appLockContext: appLockContext,
            notificationController: nil,
            applicationBindings: applicationBindings,
            initialPresentationDataAndSettings: initialPresentationDataAndSettings,
            networkArguments: networkArguments,
            hasInAppPurchases: buildConfig.isAppStoreBuild && buildConfig.apiId == 1,
            rootPath: rootPath,
            legacyBasePath: appGroupPath,
            apsNotificationToken: .single(nil),
            voipNotificationToken: .single(nil),
            firebaseSecretStream: .never(),
            setNotificationCall: { _ in
            },
            navigateToChat: { _, _, _, _ in
            }, displayUpgradeProgress: { _ in
            },
            appDelegate: nil
        )
        sharedTempContext = sharedContext

        return sharedContext.activeAccountContexts
        |> take(1)
        |> mapToSignal { accounts -> Signal<AccountContext, NoError> in
            guard let primary = accounts.primary, accounts.accounts.allSatisfy({ id, context, _ in
                context.account.id == id && environments[id] == context.account.testingEnvironment
            }), let context = accounts.accounts.first(where: { $0.0 == (currentId ?? primary.account.id) })?.1 else {
                return .complete()
            }
            return .single(context)
        }
    }
}
