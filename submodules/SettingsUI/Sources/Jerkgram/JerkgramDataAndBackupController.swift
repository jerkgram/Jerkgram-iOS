import Foundation
import UIKit
import StorageUsageScreen
import AlertUI
import Display
import SwiftSignalKit
import TelegramPresentationData
import PresentationDataUtils
import ItemListUI
import AccountContext
import TelegramCore
import JerkgramCore

private final class JerkgramDataAndBackupListController: ItemListController {
    var refreshStorage: (() -> Void)?
    var importObserver: NSObjectProtocol?
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.refreshStorage?()
    }
    deinit {
        if let observer = self.importObserver { NotificationCenter.default.removeObserver(observer) }
        JerkgramWave1Instrumentation.add("liveDataBackupControllers", -1)
    }
}

private struct JerkgramDataUIState: Equatable {
    var configuration: JerkgramRetentionConfiguration
    var measurement: JerkgramLocalStorageMeasurement? = nil
    var isCleaning = false
    var archiveOwnerUnavailable = false
    var captureAvailability = JerkgramCaptureAvailability.available
    var incompleteArchiveImport = false
    var pendingClearCategories: Set<String>? = []
    var retentionConfirmationNeeded = false
}

private final class JerkgramDataUIArguments {
    let cleanup: (Set<String>) -> Void
    let decimalSeparator: String
    let action: (String) -> Void
    let toggle: (String, Bool) -> Void
    init(decimalSeparator: String, cleanup: @escaping (Set<String>) -> Void = { _ in }, action: @escaping (String) -> Void, toggle: @escaping (String, Bool) -> Void) {
        self.cleanup = cleanup
        self.decimalSeparator = decimalSeparator
        self.action = action
        self.toggle = toggle
    }
}

private enum JerkgramDataUIEntry: ItemListNodeEntry {
    case overview(JerkgramLocalStorageMeasurement, Bool)
    case header(Int32, String)
    case summary(Int32, Int32, String, String)
    case action(Int32, Int32, String, String, String)
    case toggle(Int32, Int32, String, String, Bool)
    case info(Int32, String)

    var section: ItemListSectionId {
        switch self {
        case .overview: return 0
        case let .header(section, _), let .summary(section, _, _, _), let .action(section, _, _, _, _), let .toggle(section, _, _, _, _), let .info(section, _): return section
        }
    }
    var stableId: Int32 {
        switch self {
        case .overview: return 0
        case let .header(section, _): return section * 1000
        case let .summary(section, index, _, _): return section * 1000 + index
        case let .action(section, index, _, _, _), let .toggle(section, index, _, _, _): return section * 1000 + index
        case let .info(section, _): return section * 1000 + 999
        }
    }
    static func == (lhs: Self, rhs: Self) -> Bool { return lhs.stableId == rhs.stableId && String(describing: lhs) == String(describing: rhs) }
    static func < (lhs: Self, rhs: Self) -> Bool { return lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! JerkgramDataUIArguments
        switch self {
        case let .overview(measurement, isCleaning):
            return JerkgramStorageSettingsHeaderItem(theme: presentationData.theme, strings: presentationData.strings, decimalSeparator: arguments.decimalSeparator, measurement: measurement, isCleaning: isCleaning, cleanup: arguments.cleanup)
        case let .header(_, title):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: title, sectionId: self.section)
        case let .summary(_, _, title, value):
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: title, label: value, labelStyle: .multilineDetailText,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case let .action(_, _, title, value, action):
            if action == "export" || action == "import" || action == "cleanup" || action == "botbridgeDiagnostics" {
                return ItemListActionItem(
                    presentationData: presentationData, systemStyle: .glass, title: title,
                    kind: .generic, alignment: .center,
                    sectionId: self.section, style: .blocks,
                    action: { arguments.action(action) }
                )
            }
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: title, label: value, labelStyle: .multilineDetailText,
                sectionId: self.section, style: .blocks,
                disclosureStyle: action == "perChat" ? .arrow : .none,
                action: { arguments.action(action) }
            )
        case let .toggle(_, _, title, action, value):
            return ItemListSwitchItem(
                presentationData: presentationData, systemStyle: .glass,
                title: title, value: value, maximumNumberOfLines: 0, sectionId: self.section,
                style: .blocks, updated: { arguments.toggle(action, $0) },
                action: { arguments.toggle(action, !value) }
            )
        case let .info(_, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private func jerkgramDurationTitle(_ value: JerkgramHistoryDuration, strings: JerkgramStrings) -> String {
    switch value {
    case .disabled: return strings.disabled
    case .days7: return strings.days(7)
    case .days30: return strings.days(30)
    case .days90: return strings.days(90)
    case .forever: return strings.forever
    }
}

private func jerkgramMediaLimitTitle(_ value: JerkgramMediaByteLimit, strings: JerkgramStrings) -> String {
    switch value {
    case .disabled: return strings.disabled
    case .megabytes250: return "250 MB"
    case .megabytes500: return "500 MB"
    case .gigabytes1: return "1 GB"
    case .gigabytes2: return "2 GB"
    case .gigabytes5: return "5 GB"
    case .unlimited: return strings.unlimited
    }
}

private func jerkgramDataEntries(state: JerkgramDataUIState, strings: JerkgramStrings) -> [JerkgramDataUIEntry] {
    let policy = state.configuration.accountPolicy
    let ru = strings.languageCode.hasPrefix("ru")
    let measured = state.measurement
    var entries: [JerkgramDataUIEntry] = [
        .header(1, strings.retentionRules),
        .action(1, 1, ru ? "Срок хранения истории сообщений" : "Message History Duration", jerkgramDurationTitle(policy.historyDuration, strings: strings), "duration"),
        .action(1, 2, strings.recoveredMediaLimit, jerkgramMediaLimitTitle(policy.mediaByteLimit, strings: strings), "media"),
        .toggle(1, 3, strings.archiveSecretChats, "secretChats", policy.archiveSecretChats),
        .action(1, 4, strings.perChatRules, "", "perChat"),
    ]
    if let measured { entries.insert(.overview(measured, state.isCleaning), at: 0) }
    if let measured, measured.profileHistoryBytes > 0 {
        let database = ByteCountFormatter.string(fromByteCount: measured.profileDatabaseBytes, countStyle: .file)
        let journal = ByteCountFormatter.string(fromByteCount: measured.profileJournalBytes, countStyle: .file)
        let auxiliary = ByteCountFormatter.string(fromByteCount: measured.profileAuxiliaryBytes, countStyle: .file)
        entries.append(.info(0, ru ? "История профилей: база \(database), журнал SQLite \(journal), другие файлы \(auxiliary). Это размеры файлов на устройстве; размер экспортированного архива может отличаться." : "Profile history: database \(database), SQLite journal \(journal), other files \(auxiliary). These are local file sizes; the exported archive size can differ."))
    }
    if measured?.incomplete == true {
        entries.append(.info(2, ru ? "Часть файлов недоступна. Показан неполный объём." : "Some files are unavailable. The measured size is incomplete."))
    }
    if policy.historyDuration == .forever && policy.mediaByteLimit == .unlimited {
        entries.append(.info(1, strings.foreverUnlimitedWarning))
    }
    entries.append(contentsOf: [
        .header(3, strings.backup),
        .action(3, 1, strings.exportArchive, strings.archiveFormat, "export"),
        .action(3, 2, strings.importArchive, strings.archiveFormat, "import"),
        .info(3, strings.backupAccountHint(state.configuration.accountPeerId)),
    ])
    if state.archiveOwnerUnavailable {
        entries.append(.info(5, ru ? "Локальный архив недоступен для этого сеанса. Сохранённые файлы не удалены." : "The local archive is unavailable for this session. Existing files have not been deleted."))
    } else {
        if state.retentionConfirmationNeeded {
            entries.append(.info(5, ru ? "Подтвердите сроки хранения истории сообщений и лимит медиа для этого аккаунта, чтобы включить автоматическую очистку. Старые данные сохраняются до подтверждения." : "Confirm the message-history duration and media limit for this account to enable automatic cleanup. Existing data is retained until confirmed."))
        }
        if state.captureAvailability.storageUnavailable || state.captureAvailability.droppedNewEvents > 0 {
            var warning = ru ? "Хранилище истории временно недоступно. Ранее сохранённые данные не удалены." : "History storage is temporarily unavailable. Previously committed data has not been deleted."
            if !state.captureAvailability.storageUnavailable {
                warning = ru ? "В этом сеансе возникал сбой записи истории." : "History capture encountered a write failure in this session."
            }
            if state.captureAvailability.droppedNewEvents > 0 {
                warning += ru ? " Новые записи, не сохранённые после сбоя: \(state.captureAvailability.droppedNewEvents)." : " New captures not persisted after the failure: \(state.captureAvailability.droppedNewEvents)."
            }
            entries.append(.info(6, warning))
        }
        if let pending = state.pendingClearCategories {
            if !pending.isEmpty {
                let names = JerkgramLocalDataCategory.allCases.filter { pending.contains($0.rawValue) }.map { category -> String in
                    switch category {
                    case .messages: return ru ? "История сообщений" : "Message History"
                    case .profiles: return ru ? "История профилей" : "Profile History"
                    case .media: return ru ? "Восстановленные медиа" : "Recovered Media"
                    }
                }.joined(separator: ", ")
                entries.append(.info(8, (ru ? "Предыдущая очистка могла быть прервана: " : "An earlier clear may have been interrupted: ") + names +
                    (ru ? ". При необходимости повторите выбранную очистку; новые записи не удаляются автоматически из-за этого статуса." : ". Repeat the selected clear if necessary; this status never automatically deletes newer records.")))
            }
        } else {
            entries.append(.info(8, ru ? "Статус предыдущей очистки недоступен. Никакая дополнительная очистка не запускается автоматически." : "Previous clear status is unavailable. No extra clear is automatically started."))
        }
        if state.incompleteArchiveImport {
            entries.append(.info(7, ru ? "Импорт мог быть прерван. Повторите импорт исходного файла для завершения; ранее очищенные данные не восстанавливаются автоматически." : "An import may have been interrupted. Re-select the original file to finish; cleared data is never restored automatically."))
        }
    }
    if jerkgramResearchSettingsVisible {
        entries.append(contentsOf: [
            .header(4, "BOTBRIDGE1"),
            .action(4, 1, ru ? "Экспорт диагностики BOTBRIDGE1" : "Export BOTBRIDGE1 Diagnostics", "", "botbridgeDiagnostics"),
        ])
    }
    return entries.sorted()
}

public func jerkgramDataAndBackupController(context: AccountContext) -> ViewController {
    let accountPeerId = context.account.peerId.toInt64()
    let initial = JerkgramDataUIState(
        configuration: context.account.jerkgramArchiveAccessAllowed()
            ? JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
            : JerkgramRetentionConfiguration(accountPeerId: accountPeerId),
        archiveOwnerUnavailable: !context.account.jerkgramArchiveAccessAllowed()
    )
    let stateValue = Atomic(value: initial)
    let statePromise = ValuePromise(initial, ignoreRepeated: true)
    weak var actionTarget: ItemListController?

    var measuring = false
    var needsStorageRefresh = false
    weak var clearProgress: JerkgramStorageClearProgressView?

    func showFailure() {
        guard let controller = actionTarget else { return }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let ru = presentationData.strings.jerkgram.languageCode.hasPrefix("ru")
        controller.present(textAlertController(context: context, title: nil, text: ru ? "Операция не завершена. Попробуйте ещё раз." : "The operation did not finish. Please try again.", actions: [TextAlertAction(type: .defaultAction, title: presentationData.strings.Common_OK, action: {})]), in: .window(.root))
    }

    func update(authorizeHistory: Bool = false, authorizeMedia: Bool = false,
                _ transform: (inout JerkgramRetentionConfiguration) -> Void) {
        guard context.account.jerkgramArchiveAccessAllowed() else { showFailure(); return }
        guard !stateValue.with({ $0.isCleaning }), let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountPeerId) else { return }
        defer { JerkgramLocalStorageOperations.end(accountPeerId: accountPeerId, lease: lease) }
        var next = stateValue.with { $0 }
        next.configuration = JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
        transform(&next.configuration)
        do {
            try JerkgramRetentionRuntime.save(next.configuration, authorizeAutomaticHistoryRetention: authorizeHistory,
                authorizeAutomaticMediaRetention: authorizeMedia)
            next.retentionConfirmationNeeded = JerkgramRetentionRuntime.historyConfirmationNeeded(accountPeerId: accountPeerId)
                || JerkgramRetentionRuntime.mediaConfirmationNeeded(accountPeerId: accountPeerId)
            let _ = stateValue.modify { _ in next }
            statePromise.set(next)
            if authorizeHistory || authorizeMedia { jerkgramRequestNativeMediaMaintenance(account: context.account) }
            if authorizeHistory { jerkgramRequestNativeHistoryRetention(account: context.account) }
        } catch { showFailure() }
    }

    func refreshStorage() {
        guard !stateValue.with({ $0.isCleaning }) else { return }
        if measuring { needsStorageRefresh = true; return }
        measuring = true
        let accountRoot = jerkgramDataCoreRootURL().appendingPathComponent("accounts", isDirectory: true).appendingPathComponent(String(accountPeerId), isDirectory: true)
        let mediaRoot = URL(fileURLWithPath: context.engine.resources.mediaBasePath, isDirectory: true).appendingPathComponent("ghostbase-deleted-media", isDirectory: true)
        let profileRoot = URL(fileURLWithPath: context.account.basePath, isDirectory: true).appendingPathComponent("jerkgram-profile-history", isDirectory: true)
        Queue.concurrentDefaultQueue().async {
            let allowed = context.account.jerkgramArchiveAccessAllowed()
            let measured: JerkgramLocalStorageMeasurement? = allowed
                ? JerkgramLocalStorageMeasurement.measure(accountDirectory: accountRoot, mediaDirectory: mediaRoot, profileDirectory: profileRoot)
                : nil
            let pendingImport = allowed && jerkgramArchiveHasIncompleteImport(account: context.account)
            let pendingClear: Set<String>? = allowed ? jerkgramArchivePendingClearCategories(account: context.account) : []
            let availability = allowed ? JerkgramCaptureRecorder.captureAvailability(accountPeerId: accountPeerId) : .available
            let retentionConfirmationNeeded = allowed && (JerkgramRetentionRuntime.historyConfirmationNeeded(accountPeerId: accountPeerId)
                || JerkgramRetentionRuntime.mediaConfirmationNeeded(accountPeerId: accountPeerId))
            Queue.mainQueue().async {
                measuring = false
                let repeatMeasurement = needsStorageRefresh
                needsStorageRefresh = false
                if repeatMeasurement || stateValue.with({ $0.isCleaning }) {
                    refreshStorage()
                    return
                }
                let next = stateValue.modify { current -> JerkgramDataUIState in
                    var current = current
                    let stillAllowed = allowed && context.account.jerkgramArchiveAccessAllowed()
                    current.archiveOwnerUnavailable = !stillAllowed
                    current.measurement = stillAllowed ? measured : nil
                    current.configuration = stillAllowed ? JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
                        : JerkgramRetentionConfiguration(accountPeerId: accountPeerId)
                    current.captureAvailability = stillAllowed ? availability : .available
                    current.incompleteArchiveImport = stillAllowed && pendingImport
                    current.pendingClearCategories = stillAllowed ? pendingClear : []
                    current.retentionConfirmationNeeded = stillAllowed && retentionConfirmationNeeded
                    return current
                }
                statePromise.set(next)
            }
        }
    }

    func deleteSelected(_ selected: Set<JerkgramLocalDataCategory>) {
        guard context.account.jerkgramArchiveAccessAllowed() else { showFailure(); return }
        guard !selected.isEmpty, let controller = actionTarget,
              !stateValue.with({ $0.isCleaning }),
              let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountPeerId) else { return }
        let next = stateValue.modify { current -> JerkgramDataUIState in
            var current = current; current.isCleaning = true; return current
        }
        statePromise.set(next)
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let overlay = JerkgramStorageClearProgressView(presentationData: presentationData)
        overlay.frame = controller.view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(overlay)
        overlay.updateLayout(size: controller.view.bounds.size, bottomInset: controller.view.safeAreaInsets.bottom)
        clearProgress = overlay
        let finished = Atomic<Bool>(value: false)
        func finish(_ failed: Bool, journal: JerkgramMultiOwnerClearJournal? = nil, intent: JerkgramMultiOwnerClearIntent? = nil) {
            guard !finished.swap(true) else { return }
            Queue.concurrentDefaultQueue().async {
                var didFail = failed
                if !didFail, let journal, let intent {
                    do { try journal.finish(intent) } catch { didFail = true }
                }
                let resultFailed = didFail
                Queue.mainQueue().async {
                    clearProgress?.setProgress(1.0); clearProgress?.removeFromSuperview(); clearProgress = nil
                    JerkgramLocalStorageOperations.end(accountPeerId: accountPeerId, lease: lease)
                    let next = stateValue.modify { current -> JerkgramDataUIState in
                        var current = current; current.isCleaning = false; return current
                    }
                    statePromise.set(next)
                    if resultFailed { showFailure() }
                    refreshStorage()
                }
            }
        }
        Queue.concurrentDefaultQueue().async {
            let journal: JerkgramMultiOwnerClearJournal
            let intent: JerkgramMultiOwnerClearIntent
            do {
                guard context.account.jerkgramArchiveAccessAllowed() else { throw JerkgramCoreError.archiveOwnerUnavailable }
                journal = try jerkgramMultiOwnerClearJournal()
                intent = try journal.beginConfirmed(owner: jerkgramArchiveJournalOwner(context.account), categories: Set(selected.map(\.rawValue)))
            } catch { finish(true); return }
            let clearOtherStores = {
                Queue.concurrentDefaultQueue().async {
                    do {
                        var messageGeneration: String?
                        try JerkgramCaptureRecorder.withFlushedWrites(accountPeerId: accountPeerId) {
                            guard context.account.jerkgramArchiveAccessAllowed() else { throw JerkgramCoreError.archiveOwnerUnavailable }
                            let store = JerkgramJSONLEventStore(rootURL: jerkgramDataCoreRootURL())
                            try JerkgramSelectiveCleanup.apply(accountPeerId: accountPeerId, categories: selected,
                                store: store, rootURL: jerkgramDataCoreRootURL(), didPublish: {
                                    messageGeneration = JerkgramCaptureRecorder.markClearCommitted(accountPeerId: accountPeerId, categories: selected)
                                })
                            if selected.contains(.media) {
                                try jerkgramWithRetainedMediaExclusiveAccess {
                                    guard context.account.jerkgramArchiveAccessAllowed() else { throw JerkgramCoreError.archiveOwnerUnavailable }
                                    let root = URL(fileURLWithPath: context.engine.resources.mediaBasePath, isDirectory: true)
                                        .appendingPathComponent("ghostbase-deleted-media", isDirectory: true)
                                    try JerkgramSelectiveCleanup.removeFiles(in: root,
                                        ownedRoot: URL(fileURLWithPath: context.engine.resources.mediaBasePath, isDirectory: true))
                                }
                            }
                        }
                        if selected.contains(.messages) {
                            guard let messageGeneration else { finish(true, journal: journal, intent: intent); return }
                            let didFinish = Atomic<Bool>(value: false)
                            let _ = jerkgramClearNativeMessageHistory(account: context.account, generation: messageGeneration)
                                .startStandalone(next: { success in
                                    if !didFinish.swap(true) { finish(!success, journal: journal, intent: intent) }
                                }, completed: {
                                    if !didFinish.swap(true) { finish(true, journal: journal, intent: intent) }
                                })
                        } else { finish(false, journal: journal, intent: intent) }
                    } catch { finish(true, journal: journal, intent: intent) }
                }
            }
            if selected.contains(.profiles) {
                jerkgramClearLocalProfileHistory(account: context.account, completion: { result in
                    switch result {
                    case .success: clearOtherStores()
                    case .failure: finish(true, journal: journal, intent: intent)
                    }
                })
            } else { clearOtherStores() }
        }
    }

    func confirmDeletion(_ identifiers: Set<String>) {
        let selected = Set(identifiers.compactMap(JerkgramLocalDataCategory.init(rawValue:)))
        guard !selected.isEmpty, let controller = actionTarget, !stateValue.with({ $0.isCleaning }) else { return }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let ru = presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let names = JerkgramLocalDataCategory.allCases.filter { selected.contains($0) }.map { category -> String in
            switch category {
            case .profiles: return ru ? "История профилей" : "Profile History"
            case .media: return ru ? "Восстановленные медиа" : "Recovered Media"
            case .messages: return ru ? "История сообщений" : "Message History"
            }
        }.joined(separator: ", ")
        let text = (ru ? "Очистить локальные данные Jerkgram: " : "Clear local Jerkgram data: ") + names +
            (ru ? "? Будут очищены выбранные записи в хранилищах, охваченных этой операцией. Обычные сообщения на сервере не удаляются. Копии в других хранилищах, резервных копиях и экспортированных файлах могут остаться. Физическое стирание не гарантируется." : "? This clears selected records in the stores covered by this operation. Ordinary server messages are not deleted. Copies in other stores, backups and exported files may remain. Physical erasure is not guaranteed.")
        controller.present(textAlertController(context: context, title: ru ? "Удаление локальных данных" : "Delete Local Data", text: text,
            actions: [TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                      TextAlertAction(type: .destructiveAction, title: presentationData.strings.Common_Delete, action: { deleteSelected(selected) })]), in: .window(.root))
    }

    let durations: [JerkgramHistoryDuration] = [.disabled, .days7, .days30, .days90, .forever]
    let mediaLimits: [JerkgramMediaByteLimit] = [.disabled, .megabytes250, .megabytes500, .gigabytes1, .gigabytes2, .gigabytes5, .unlimited]
    let arguments = JerkgramDataUIArguments(decimalSeparator: context.sharedContext.currentPresentationData.with { $0 }.dateTimeFormat.decimalSeparator, cleanup: confirmDeletion, action: { action in
        guard !stateValue.with({ $0.isCleaning }) else { return }
        switch action {
        case "duration", "media":
            guard !stateValue.with({ $0.isCleaning }), let controller = actionTarget else { return }
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let strings = presentationData.strings.jerkgram
            let sheet = ActionSheetController(presentationData: presentationData)
            var choices: [ActionSheetItem] = []
            if action == "duration" {
                for value in durations {
                    choices.append(ActionSheetCheckboxItem(title: jerkgramDurationTitle(value, strings: strings), label: "", value: value == stateValue.with({ $0.configuration.accountPolicy.historyDuration }), action: { _ in
                        update(authorizeHistory: true) { $0.accountPolicy.historyDuration = value }
                        sheet.dismissAnimated()
                    }))
                }
            } else {
                for value in mediaLimits {
                    choices.append(ActionSheetCheckboxItem(title: jerkgramMediaLimitTitle(value, strings: strings), label: "", value: value == stateValue.with({ $0.configuration.accountPolicy.mediaByteLimit }), action: { _ in
                        update(authorizeMedia: true) { $0.accountPolicy.mediaByteLimit = value }
                        sheet.dismissAnimated()
                    }))
                }
            }
            sheet.setItemGroups([ActionSheetItemGroup(items: choices), ActionSheetItemGroup(items: [ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, action: { sheet.dismissAnimated() })])])
            controller.present(sheet, in: .window(.root))
        case "export":
            if let controller = actionTarget { jerkgramPresentArchiveExport(context: context, controller: controller) }
        case "import":
            if let controller = actionTarget { jerkgramPresentArchiveImport(context: context, controller: controller) }
        case "perChat":
            let strings = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram }
            let picker = context.sharedContext.makePeerSelectionController(
                PeerSelectionControllerParams(
                    context: context,
                    filter: [.removeSearchHeader, .excludeRecent, .doNotSearchMessages],
                    title: strings.perChatRules
                )
            )
            picker.peerSelected = { [weak picker, weak controller = actionTarget] peer, _ in
                picker?.dismiss()
                controller?.push(jerkgramChatRetentionController(
                    context: context,
                    chatPeerId: peer.id.toInt64()
                ))
            }
            actionTarget?.push(picker)
        default:
            break
        }
    }, toggle: { action, value in
        if action == "excludedHistory" { update { $0.accountPolicy.retainExcludedChats = value } }
        if action == "secretChats" {
            update { $0.accountPolicy.archiveSecretChats = value }
        }
    })

    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get())
    |> deliverOnMainQueue
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = presentationData.strings.jerkgram
        return (
            ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text(strings.languageCode.hasPrefix("ru") ? "Хранение и перенос данных" : "Storage and Data Transfer"),
                leftNavigationButton: nil, rightNavigationButton: nil,
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            ),
            (ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData),
                entries: jerkgramDataEntries(state: state, strings: strings),
                style: .blocks,
                animateChanges: false
            ), arguments as Any)
        )
    }
    let controller = JerkgramDataAndBackupListController(context: context, state: signal)
    JerkgramWave1Instrumentation.add("liveDataBackupControllers")
    actionTarget = controller
    controller.refreshStorage = refreshStorage
    controller.importObserver = NotificationCenter.default.addObserver(forName: Notification.Name("JerkgramSettingsDidImport"), object: nil, queue: .main) { [weak controller] notification in
        guard (notification.userInfo?["accountPeerId"] as? NSNumber)?.int64Value == accountPeerId else { return }
        controller?.refreshStorage?()
    }
    return controller
}

private func jerkgramDataCoreRootURL() -> URL {
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Jerkgram", isDirectory: true)
}

private func jerkgramChatRetentionController(
    context: AccountContext,
    chatPeerId: Int64
) -> ViewController {
    let accountPeerId = context.account.peerId.toInt64()
    let initial = JerkgramDataUIState(
        configuration: context.account.jerkgramArchiveAccessAllowed()
            ? JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
            : JerkgramRetentionConfiguration(accountPeerId: accountPeerId),
        archiveOwnerUnavailable: !context.account.jerkgramArchiveAccessAllowed()
    )
    let stateValue = Atomic(value: initial)
    let statePromise = ValuePromise(initial, ignoreRepeated: true)

    weak var actionTarget: ItemListController?

    func update(authorizeHistory: Bool = false, authorizeMedia: Bool = false,
                _ transform: (inout JerkgramChatRetentionOverride) -> Void) {
        guard context.account.jerkgramArchiveAccessAllowed() else { return }
        guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountPeerId) else { return }
        defer { JerkgramLocalStorageOperations.end(accountPeerId: accountPeerId, lease: lease) }
        var next = stateValue.with { $0 }
        // Refresh before changing the override, preserving changes made by import
        // or another account-policy screen while this page was open.
        next.configuration = JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
        var override = next.configuration.chatOverrides.first(where: { $0.chatPeerId == chatPeerId })
            ?? JerkgramChatRetentionOverride(chatPeerId: chatPeerId)
        transform(&override)
        next.configuration.chatOverrides.removeAll(where: { $0.chatPeerId == chatPeerId })
        next.configuration.chatOverrides.append(override)
        do {
            try JerkgramRetentionRuntime.save(next.configuration, authorizeAutomaticHistoryRetention: authorizeHistory,
                authorizeAutomaticMediaRetention: authorizeMedia)
            let _ = stateValue.modify { _ in next }
            statePromise.set(next)
            if authorizeHistory || authorizeMedia { jerkgramRequestNativeMediaMaintenance(account: context.account) }
            if authorizeHistory { jerkgramRequestNativeHistoryRetention(account: context.account) }
        } catch {
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let ru = presentationData.strings.jerkgram.languageCode.hasPrefix("ru")
            actionTarget?.present(textAlertController(context: context, title: nil, text: ru ? "Не удалось сохранить правило." : "Could not save this rule.", actions: [TextAlertAction(type: .defaultAction, title: presentationData.strings.Common_OK, action: {})]), in: .window(.root))
        }
    }

    let durations: [JerkgramHistoryDuration] = [.disabled, .days7, .days30, .days90, .forever]
    let mediaLimits: [JerkgramMediaByteLimit] = [.disabled, .megabytes250, .megabytes500, .gigabytes1, .gigabytes2, .gigabytes5, .unlimited]
    let arguments = JerkgramDataUIArguments(decimalSeparator: context.sharedContext.currentPresentationData.with { $0 }.dateTimeFormat.decimalSeparator, action: { action in
        guard action == "chatDuration" || action == "chatMedia", let controller = actionTarget else { return }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let strings = presentationData.strings.jerkgram
        let override = stateValue.with { $0.configuration.chatOverrides.first(where: { $0.chatPeerId == chatPeerId }) }
        let sheet = ActionSheetController(presentationData: presentationData)
        var choices: [ActionSheetItem] = []
        choices.append(ActionSheetCheckboxItem(title: strings.languageCode.hasPrefix("ru") ? "По общей настройке" : "Use Account Setting", label: "", value: action == "chatDuration" ? override?.historyDuration == nil : override?.mediaByteLimit == nil, action: { _ in
            update(authorizeHistory: action == "chatDuration", authorizeMedia: action == "chatMedia") { value in
                if action == "chatDuration" { value.historyDuration = nil } else { value.mediaByteLimit = nil }
            }
            sheet.dismissAnimated()
        }))
        if action == "chatDuration" {
            for value in durations {
                choices.append(ActionSheetCheckboxItem(title: jerkgramDurationTitle(value, strings: strings), label: "", value: override?.historyDuration == value, action: { _ in
                    update(authorizeHistory: true) { $0.historyDuration = value }
                    sheet.dismissAnimated()
                }))
            }
        } else {
            for value in mediaLimits {
                choices.append(ActionSheetCheckboxItem(title: jerkgramMediaLimitTitle(value, strings: strings), label: "", value: override?.mediaByteLimit == value, action: { _ in
                    update(authorizeMedia: true) { $0.mediaByteLimit = value }
                    sheet.dismissAnimated()
                }))
            }
        }
        sheet.setItemGroups([ActionSheetItemGroup(items: choices), ActionSheetItemGroup(items: [ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, action: { sheet.dismissAnimated() })])])
        controller.present(sheet, in: .window(.root))
    }, toggle: { action, enabled in
        if action == "chatCapture" { update { $0.captureEnabled = enabled } }
    })

    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get())
    |> deliverOnMainQueue
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let strings = presentationData.strings.jerkgram
        let override = state.configuration.chatOverrides.first(where: { $0.chatPeerId == chatPeerId })
            ?? JerkgramChatRetentionOverride(chatPeerId: chatPeerId)
        let policy = state.configuration.effectivePolicy(chatPeerId: chatPeerId).1
        let entries: [JerkgramDataUIEntry] = [
            .header(0, strings.perChatRules),
            .toggle(0, 1, strings.saveThisChat, "chatCapture", override.captureEnabled ?? true),
            .action(0, 2, strings.languageCode.hasPrefix("ru") ? "Срок хранения истории сообщений" : "Message History Duration", jerkgramDurationTitle(policy.historyDuration, strings: strings), "chatDuration"),
            .action(0, 3, strings.recoveredMediaLimit, jerkgramMediaLimitTitle(policy.mediaByteLimit, strings: strings), "chatMedia"),
            .info(0, strings.chatRuleHint(chatPeerId)),
        ]
        return (
            ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text(strings.perChatRules), leftNavigationButton: nil,
                rightNavigationButton: nil,
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            ),
            (ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData),
                entries: entries, style: .blocks, animateChanges: false
            ), arguments as Any)
        )
    }
    let controller = ItemListController(context: context, state: signal)
    actionTarget = controller
    return controller
}
