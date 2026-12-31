import Foundation
import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import TelegramPresentationData
import Display
import PresentationDataUtils
import AlertComponent
import LegacyMediaPickerUI
import StorageUsageScreen

extension DocumentArchiveReader.Contents {
    func importConfirmation(strings: JerkgramStrings, recovering: Bool) -> String {
        let ru = strings.languageCode.hasPrefix("ru")
        var text = strings.importSettingsConfirmation(self.settings.accountPeerId)
        if recovering {
            text += ru
                ? "\n\nПредыдущий импорт мог быть прерван. Повторите импорт исходного файла для завершения. Очищенные данные не восстанавливаются автоматически."
                : "\n\nAn earlier import may have been interrupted. Re-select the original file to finish; cleared data is never restored automatically."
        }
        if self.format != .v3(environmentRecorded: true) {
            text += ru
                ? "\n\nСтарый формат не записывает окружение аккаунта. Продолжайте только если архив создан этим аккаунтом в обычной (не тестовой) сети."
                : "\n\nThis older format does not record the account environment. Continue only if this archive came from this account on the production (not test) network."
        }
        if self.settings.winterV1 != nil {
            text += ru ? "\n\nАрхив заменит эффекты и украшения на устройстве и исключения этого аккаунта." : "\n\nThe archive replaces device effects and decorations and this account’s exceptions."
        }
        if self.settings.hasLegacySharedChoices {
            text += ru
                ? "\n\nОбщие настройки локального Premium и доступа к иконкам из старого архива применятся только к этому аккаунту."
                : "\n\nShared Local Premium and app icon choices from this older archive will be applied to this account only."
        }
        if case .v3 = self.format {
            text += ru
                ? "\n\nИстория и медиа добавляются к существующим данным. При прерывании повторите импорт этого архива."
                : "\n\nHistory and media are added to existing data. If interrupted, import this archive again."
        }
        return text
    }
}

/// Page-scoped picker and account-scoped write exclusion. Nothing runs until a
/// user taps a transfer row. Revalidate the actual foreground account after IO.
final class PersonalSettingsTransfer {
    private static var writing = Set<Int64>()
    // A competing record can arrive and retire between two UI emissions.
    // Once invalidated, a confirmation cannot regain its original revision.
    private static func archiveGuard(_ account: Account) -> () -> Bool {
        let revision = account.jerkgramArchiveRevision
        return { [weak account] in revision != nil && account?.jerkgramArchiveRevision == revision }
    }

    final class ConfirmationAccess {
        private let ownsArchive: () -> Bool

        init(ownsArchive: @escaping () -> Bool = { true }) {
            self.ownsArchive = ownsArchive
        }

        private let state = Atomic<Bool?>(value: nil)
        private let observer = MetaDisposable()

        @discardableResult
        func receive(_ granted: Bool) -> Bool {
            return self.state.modify { previous in previous == false ? false : granted } == true
        }

        var allowed: Bool { self.ownsArchive() && self.state.with { $0 == true } }

        // The deadline applies to obtaining initial permission only. Keep the
        // observer through the operation, including asynchronous Postbox work.
        func observe(_ source: Signal<Bool, NoError>, revoked: @escaping () -> Void = {}) -> Signal<Bool, NoError> {
            let ready = ValuePromise<Bool>(ignoreRepeated: true)
            self.observer.set((source |> then(.single(false))).startStrict(next: { [weak self] value in
                guard let self else { return }
                let accepted = self.receive(value)
                ready.set(accepted)
                if !accepted { revoked() }
            }))
            return ready.get()
            |> take(1)
            |> timeout(5.0, queue: .mainQueue(), alternate: .single(false))
            |> deliverOnMainQueue
        }

        func cancel() {
            self.receive(false)
            self.observer.dispose()
        }

        deinit {
            self.observer.dispose()
        }
    }

    private final class WriteLease {
        private let id: Int64
        private let lease: UUID
        let access: ConfirmationAccess

        convenience init?(_ id: Int64, ownsArchive: @escaping () -> Bool) {
            self.init(id, access: ConfirmationAccess(ownsArchive: ownsArchive))
        }

        init?(_ id: Int64, access: ConfirmationAccess) {
            precondition(Thread.isMainThread)
            guard !PersonalSettingsTransfer.writing.contains(id),
                  let lease = JerkgramLocalStorageOperations.begin(accountPeerId: id) else { return nil }
            self.lease = lease
            PersonalSettingsTransfer.writing.insert(id)
            self.access = access
            self.id = id
        }

        deinit {
            self.access.cancel()
            let id = self.id
            JerkgramLocalStorageOperations.end(accountPeerId: id, lease: self.lease)
            Queue.mainQueue().async { PersonalSettingsTransfer.writing.remove(id) }
        }
    }

    private let context: AccountContext
    private weak var page: ViewController?
    private let admission = MetaDisposable()
    private var pendingExport: PreparedExportPresentation?
    private var reading: DocumentArchiveSelection?
    private var busy = false
    private var importing = false
    private var generation = UUID()
    private var requestAccess: () -> Bool = { false }

    // Bind the entire interaction, including Files and the time the
    // confirmation is on screen. A lease must never acquire a newer owner.
    private func beginRequest(importing: Bool = false) -> UUID {
        self.pendingExport?.revoke()
        self.pendingExport = nil
        self.generation = UUID()
        self.importing = importing
        self.requestAccess = Self.archiveGuard(self.context.account)
        return self.generation
    }

    init(context: AccountContext) {
        self.context = context
        self.storageValue.set(Storage(ownerUnavailable: !context.account.jerkgramArchiveAccessAllowed))
    }

    deinit {
        if let pendingExport { DispatchQueue.main.async { pendingExport.revoke() } }
        self.admission.dispose()
        self.storageAccess.dispose()
        _ = self.scan?.swap(false)
    }

    private var peer: Int64 { self.context.account.peerId.toInt64() }
    private static func identity(_ account: Account) -> DocumentImportJournal.Owner {
        .init(recordId: account.id.int64, peerId: account.peerId.toInt64(), isTesting: account.testingEnvironment)
    }

    private static func historyStore(_ account: Account) -> DocumentHistoryStore {
        let owner = identity(account)
        return DocumentHistoryStore(base: URL(fileURLWithPath: account.basePath, isDirectory: true), owner: owner)
    }
    private var data: PresentationData { self.context.sharedContext.currentPresentationData.with { $0 } }
    private var strings: JerkgramSettingsStrings { JerkgramSettingsStrings(language: self.data.strings.baseLanguageCode) }
    private var ru: Bool { self.strings.russian }

    private var visible: Bool {
        guard let page = self.page, let window = page.viewIfLoaded?.window, !window.isHidden,
              let navigation = page.navigationController as? NavigationController,
              navigation.topViewController === page, !page.isBeingDismissed else { return false }
        return window.windowScene?.activationState == .foregroundActive
    }

    private enum ArchiveSession: Equatable {
        case hidden
        case unavailable
        case ready
    }

    private var archiveSession: Signal<ArchiveSession, NoError> {
        let shared = self.context.sharedContext
        let account = self.context.account
        return combineLatest(shared.activeAccountContexts, shared.appLockContext.isPasscodeLocked, shared.applicationBindings.applicationInForeground)
        |> map { accounts, locked, foreground -> ArchiveSession in
            guard foreground, !locked, accounts.primary?.account === account,
                  accounts.accounts.contains(where: { $0.0 == account.id && $0.1.account === account }) else { return .hidden }
            return account.jerkgramArchiveAccessAllowed ? .ready : .unavailable
        }
        |> distinctUntilChanged
    }

    private var accountAccess: Signal<Bool, NoError> {
        return self.archiveSession |> map { $0 == .ready }
    }

    // A selected URL is not continuing permission. Stop the ZIP stream and
    // its Postbox preview together on lock, background, account loss or disposal.
    static func preflight<Output>(access: Signal<Bool, NoError>, ownsArchive: @escaping () -> Bool = { true }, read: @escaping (@escaping () -> Bool) -> Signal<Output, NoError>) -> Signal<Output, NoError> {
        return Signal { subscriber in
            let gate = ConfirmationAccess(ownsArchive: ownsArchive)
            let ready = gate.observe(access, revoked: subscriber.putCompletion)
            let task = (ready
            |> mapToSignal { allowed -> Signal<Output, NoError> in
                guard allowed, gate.allowed else { return .complete() }
                return read({ gate.allowed }) |> deliverOnMainQueue
            }
            |> take(1)).start(next: { result in
                if gate.allowed { subscriber.putNext(result) }
            }, completed: subscriber.putCompletion)
            return ActionDisposable {
                gate.cancel()
                task.dispose()
            }
        }
    }

    private func admitted(_ ticket: UUID, presentationOnly: Bool = false, _ action: @escaping (PersonalSettingsTransfer) -> Void) {
        guard self.generation == ticket else { return }
        let access = self.archiveSession
        |> then(.single(.hidden))
        |> timeout(5.0, queue: .mainQueue(), alternate: .single(.hidden))
        |> take(1)
        |> deliverOnMainQueue
        let request = MetaDisposable()
        self.admission.set(request)
        request.set(access.startStrict(next: { [weak self] session in
            guard let self, self.generation == ticket else { return }
            self.busy = false
            guard session != .hidden, self.visible else { return }
            guard presentationOnly || (session == .ready && self.requestAccess()) else {
                let strings = self.data.strings
                self.page?.present(textAlertController(context: self.context,
                    title: self.importing ? strings.jerkgram.importArchive : strings.jerkgram.exportArchive,
                    text: strings.jerkgram.archiveErrorAccount,
                    actions: [TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})]), in: .window(.root))
                return
            }
            action(self)
        }))
    }

    private func alert(_ text: String, title: String = "Jerkgram", confirm: String? = nil, action: (() -> Void)? = nil) {
        guard self.visible else { return }
        var actions: [TextAlertAction] = []
        if let confirm, let action {
            actions.append(TextAlertAction(type: .genericAction, title: self.data.strings.Common_Cancel, action: {}))
            actions.append(TextAlertAction(type: .defaultAction, title: confirm, action: action))
        } else {
            actions.append(TextAlertAction(type: .defaultAction, title: self.data.strings.Common_OK, action: {}))
        }
        self.page?.present(textAlertController(context: self.context, title: title, text: text, actions: actions), in: .window(.root))
    }

    private func failed() {
        self.busy = false
        self.alert(self.ru ? "Не удалось завершить перенос. Проверьте аккаунт и файл настроек." : "Could not complete the transfer. Check the account and settings file.")
    }

    func start(from page: ViewController, importing: Bool) {
        precondition(Thread.isMainThread)
        guard !self.busy else { return }
        self.page = page
        if importing && Self.writing.contains(self.peer) { return }
        let ticket = self.beginRequest(importing: importing)
        self.busy = true
        // Build203 shows both actions even for a test session. Presenting
        // a choice does not grant permission to inspect or publish a file.
        self.admitted(ticket, presentationOnly: true) { owner in
            if importing {
                owner.pick(ticket)
            } else {
                owner.chooseProtection(ticket)
            }
        }
    }

    struct Storage: Equatable {
        enum Verification { case matching, changed, unavailable }
        var bytes: Int64 = 0
        var measurement: JerkgramLocalStorageMeasurement.Display?
        var phase: DocumentImportJournal.Intent.Phase?
        var incomplete = false
        var verification: Verification?
        var canRecover = false
        var pendingClear: Set<String>? = []
        var emptyPending: Set<String> = []
        var profileRecoveryUnresolved = false
        var legacyImportPending = false
        var ownerUnavailable = false
        var captureStatus: JerkgramHistoryCaptureStatus?

        // A missing, old, unrelated or inconsistent receipt cannot authorize
        // changes to the defaults domain, even if the preview is still current.
        static func install(_ receipt: PersonalImportReceipt?, for marker: DocumentImportJournal.Intent,
                            account: Int64, preview: PersonalSettingsArchive.ImportPreview,
                            suiteName: String? = nil, allowed: () -> Bool) -> (committed: Bool, installed: Bool) {
            guard let receipt, receipt.confirmsOrganization, !marker.owner.isTesting, marker.owner.peerId == account,
                  marker.phase == .mutationStarted,
                  receipt.matches(recordId: marker.owner.recordId, peer: account, operation: marker.operationId,
                                  manifestSHA256: marker.manifestSHA256),
                  preview.record == nil || preview.record == marker.owner.recordId,
                  receipt.keys == preview.keys, receipt.settingsValues == preview.recoveryValues,
                  receipt.settingsDigest == preview.digest(operation: marker.operationId) else { return (false, false) }
            return (true, preview.install(committed: true, account: account, suiteName: suiteName, allowed: allowed))
        }

        // Run off main. A read through the in-process defaults cache alone
        // does not establish that the domain accepted the batch.
        static func confirmDefaults(_ receipt: PersonalImportReceipt, account: Int64,
                                    defaults: UserDefaults = .standard, synchronize: () -> Bool = {
            CFPreferencesSynchronize(kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }) -> Bool {
            guard let operation = UUID(uuidString: receipt.operationId),
                  receipt.keys.isEmpty || synchronize() else { return false }
            return PersonalSettingsArchive.ImportPreview.verified(account: account, record: receipt.recordId, operation: operation,
                keys: receipt.keys, digest: receipt.settingsDigest, defaults: defaults)
        }

        // A later edit and a non-durable defaults write can look identical.
        // Report the comparison, never infer the cause or replay the import.
        static func verify(_ status: PersonalImportStatus, account: Int64, pending: DocumentImportJournal.Intent?, defaults: UserDefaults = .standard) -> Verification? {
            switch status {
            case .none: return nil
            case .unavailable: return .unavailable
            case let .committed(receipt):
                guard let operation = UUID(uuidString: receipt.operationId) else { return .unavailable }
                if let pending, pending.owner.isTesting || pending.owner.peerId != account || !receipt.matches(
                    recordId: pending.owner.recordId, peer: account, operation: pending.operationId, manifestSHA256: pending.manifestSHA256) {
                    return nil // previous operation, not evidence for this marker
                }
                if pending != nil && !receipt.confirmsOrganization { return .unavailable }
                guard PersonalSettingsArchive.ImportPreview.verified(account: account, record: receipt.recordId, operation: operation,
                    keys: receipt.keys, digest: receipt.settingsDigest, defaults: defaults) else { return .changed }
                return pending == nil ? nil : .matching
            }
        }
    }

    private let storageValue = ValuePromise(Storage(), ignoreRepeated: true)
    private let cleaningValue = ValuePromise(false, ignoreRepeated: true)
    var cleaning: Signal<Bool, NoError> { self.cleaningValue.get() }

    private struct StorageSelection {
        let messages: JerkgramMessageHistorySelection
        let conversationMedia: JerkgramConversationMediaSelection
        let restored: DocumentHistoryStore.Review?
        let restoredMedia: [DocumentArchiveMedia.Stored]
        let profiles: JerkgramProfileHistorySelection?
        let attachments: JerkgramAttachmentSelection?
        let review: JerkgramLocalStorageMeasurement.Review
        let events: DocumentHistoryStore.LegacyReview?
        let generation: JerkgramLegacyProfileHistoryToken?
        let clear: DocumentImportJournal.Clear?
        let emptyPending: Set<String>
    }
    private var selection: StorageSelection?
    private weak var cleanupLease: WriteLease?
    private weak var clearProgress: JerkgramStorageClearProgressView?

    private struct Recovery {
        let receipt: PersonalImportReceipt
        let pending: DocumentImportJournal.Intent?
        let finishOnly: Bool
    }
    private var recovery: Recovery?
    var storage: Signal<Storage, NoError> { self.storageValue.get() }
    private let storageAccess = MetaDisposable()
    private var storageVisible = false
    private var scan: Atomic<Bool>?
    private var pendingScan = false
    private var scratch: (DocumentImportJournal, DocumentImportJournal.ScratchPreview)?

    func watchStorage() {
        let access = self.archiveSession
        |> then(.single(.hidden))
        |> deliverOnMainQueue
        self.storageAccess.set(access.startStrict(next: { [weak self] session in
            guard let self else { return }
            if session == .ready && self.context.account.jerkgramArchiveAccessAllowed {
                self.storageVisible = true
                self.refreshStorage()
            } else {
                self.hideStorage(unavailable: session != .hidden)
            }
        }))
    }

    func leaveStorage() {
        self.storageAccess.set(nil)
        self.hideStorage()
    }

    private func hideStorage(unavailable: Bool = false) {
        self.storageVisible = false
        self.cleanupLease?.access.cancel()
        if self.clearProgress != nil {
            self.busy = false
            self.cleaningValue.set(false)
        }
        self.clearProgress?.finish(completed: false)
        self.clearProgress = nil
        self.selection = nil
        self.pendingScan = false
        _ = self.scan?.swap(false)
        self.scratch = nil
        self.recovery = nil
        self.storageValue.set(Storage(ownerUnavailable: unavailable))
    }

    private func refreshStorage() {
        guard self.storageVisible else { return }
        guard self.context.account.jerkgramArchiveAccessAllowed else { self.hideStorage(unavailable: true); return }
        if self.scan != nil {
            self.pendingScan = true
            return
        }
        let owner = Self.identity(self.context.account)
        let token = Atomic(value: true)
        self.scan = token
        let account = self.context.account
        let ownsArchive = Self.archiveGuard(account)
        let valid = { ownsArchive() && token.with { $0 } }
        Queue.concurrentDefaultQueue().async { [weak self] in
            let root = URL(fileURLWithPath: account.basePath, isDirectory: true).resolvingSymlinksInPath()
            var result = Storage()
            var pending: DocumentImportJournal.Intent?
            var scratch: (DocumentImportJournal, DocumentImportJournal.ScratchPreview)?
            do {
                let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                if valid(), let journal = try DocumentImportJournal.existingSettings(owner: owner, base: base) {
                    let preview = try journal.settingsScratch(allowed: valid)
                    pending = preview.pending
                    result = Storage(bytes: preview.eligibleBytes, phase: preview.phase, incomplete: preview.scanFailed)
                    if preview.bytes > 0 { scratch = (journal, preview) }
                }
            } catch {
                result.incomplete = true
            }
            var clear: DocumentImportJournal.Clear?
            if let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                do {
                    clear = try DocumentImportJournal.pendingClear(owner: owner, base: base)
                    result.pendingClear = clear?.pendingCategories ?? []
                } catch { result.pendingClear = nil }
                do { result.legacyImportPending = try DocumentImportJournal.legacyImport(owner: owner, base: base) != nil }
                catch { result.legacyImportPending = true }
            } else {
                result.pendingClear = nil
                result.legacyImportPending = true
            }
            let generation = jerkgramLegacyProfileHistoryToken(account: account)
            if clear?.includesPendingProfiles == true {
                result.profileRecoveryUnresolved = generation?.canDismissProfileClearNotice != true
            }
            let attachments = jerkgramReviewAttachments(account, allowed: valid)
            if attachments == nil { result.incomplete = true }
            let profiles = jerkgramReviewProfileHistory(account, allowed: valid)
            var legacy = JerkgramLocalStorageMeasurement()
            var legacyUsage: JerkgramLocalStorageMeasurement.Review.LegacyUsage?
            var events: DocumentHistoryStore.LegacyReview?
            let restored: DocumentHistoryStore.Review?
            let restoredMedia: [DocumentArchiveMedia.Stored]
            let documentsRead: Bool
            do {
                let store = Self.historyStore(account)
                let mediaFiles = try store.media.review(allowed: valid)
                restored = try store.review(allowed: valid)
                restoredMedia = mediaFiles
                documentsRead = true
            } catch {
                restored = nil
                restoredMedia = []
                documentsRead = false
                result.incomplete = true
            }
            if let media = attachments?.directory,
               let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.resolvingSymlinksInPath() {
                var review = DocumentHistoryStore.LegacyReview(documents: documents, owner: owner)
                legacy = JerkgramLocalStorageMeasurement.measure(
                    accountDirectory: documents.appendingPathComponent("Jerkgram/accounts/\(owner.peerId)", isDirectory: true),
                    mediaDirectory: media,
                    profileDirectory: root.appendingPathComponent("jerkgram-profile-history", isDirectory: true),
                    reviewAccountFile: { try review.record($0, bytes: $1) },
                    allowed: valid)
                if review.logBytes == legacy.messageHistoryBytes,
                   let usage = try? review.verifiedUsage(owner: owner, allowed: valid),
                   usage.messages >= 0, usage.profiles >= 0, usage.messages <= review.logBytes,
                   usage.profiles <= review.logBytes - usage.messages,
                   usage.media.map({ $0 >= review.mediaBytes && $0 - review.mediaBytes == review.logBytes - usage.messages - usage.profiles }) ?? true {
                    legacyUsage = usage
                }
                events = review
            } else {
                legacy.incomplete = true
            }
            // Import scratch space is not one of the storage categories.
            // Its own scan can fail without invalidating the history readers.
            if !documentsRead { legacy.incomplete = true }
            Queue.mainQueue().async { [weak self] in
                guard let self, self.scan === token else { return }
                guard self.storageVisible, token.with({ $0 }), !self.pendingScan else {
                    self.completeScan(token)
                    return
                }
                let status = self.context.account.personalImportStatus(allowed: valid)
                let history = jerkgramReviewStorageHistory(account: account, directoryReviewed: attachments != nil, allowed: valid)
                let _ = (combineLatest(status, history) |> take(1) |> deliverOnMainQueue).startStandalone(next: { [weak self] status, history in
                    guard let self, self.scan === token else { return }
                    let (messages, conversationMedia) = history
                    defer { self.completeScan(token) }
                    guard self.storageVisible, token.with({ $0 }), !self.pendingScan else { return }
                    guard ownsArchive() else {
                        if account.jerkgramArchiveAccessAllowed { self.pendingScan = true }
                        else { self.hideStorage(unavailable: true) }
                        return
                    }
                    result.verification = Storage.verify(status, account: owner.peerId, pending: pending)
                    self.recovery = nil
                    if !result.incomplete, result.pendingClear?.isEmpty == true, pending?.phase != .foldersApplied,
                       case let .committed(receipt) = status,
                       result.verification == .matching || (result.verification == .changed &&
                        PersonalSettingsArchive.ImportPreview.recovery(receipt, recordId: owner.recordId, account: owner.peerId) != nil) {
                        self.recovery = Recovery(receipt: receipt, pending: pending, finishOnly: result.verification == .matching)
                        result.canRecover = true
                    }
                    self.scratch = scratch
                    var measurement = legacy
                    if let usage = legacyUsage {
                        // The legacy event log interleaves messages, profile
                        // events and removable media references. Count each
                        // byte once, under the operation that can remove it.
                        measurement.messageHistoryBytes = usage.messages
                        measurement.profileHistoryBytes += usage.profiles
                        measurement.profileAuxiliaryBytes += usage.profiles
                        measurement.recoveredMediaBytes += legacy.messageHistoryBytes - usage.messages - usage.profiles
                    }
                    measurement.profileHistoryBytes += profiles?.bytes ?? 0
                    measurement.profileAuxiliaryBytes += (profiles?.bytes ?? 0) + (restored?.footprint.profiles ?? 0)
                    measurement.messageHistoryBytes += messages.bytes + (restored?.footprint.messages ?? 0)
                    measurement.profileHistoryBytes += restored?.footprint.profiles ?? 0
                    let importedMediaBytes = restoredMedia.reduce(restored?.footprint.media ?? 0) { $0 + $1.bytes }
                    measurement.recoveredMediaBytes += importedMediaBytes
                    let postboxRead = messages.verifiedMessagesEmpty || messages.verifiedMessagesOnly != nil
                    let review = JerkgramLocalStorageMeasurement.Review(disk: legacy,
                        pending: clear?.pendingCategories ?? [], logBytes: events?.logBytes,
                        eventMediaBytes: events?.mediaBytes ?? 0, legacyUsage: legacyUsage, importsVerified: documentsRead,
                        capturedBytes: attachments?.bytes, capturedComplete: attachments?.complete == true,
                        conversationBytes: conversationMedia.bytes, importedMediaBytes: importedMediaBytes,
                        importedMessageBytes: restored?.footprint.messages ?? 0,
                        verifiedMessageBytes: postboxRead ? messages.bytes : nil, messagesComplete: !messages.incomplete,
                        linkedMessageBytes: conversationMedia.ownerBytes, unavailableMessageBytes: conversationMedia.unavailableBytes,
                        profilesVerified: profiles?.incomplete == false, hasObserver: profiles?.hasObserver == true,
                        hasProfileRecords: (profiles?.bytes ?? 0) > 0 || (restored?.footprint.profiles ?? 0) > 0,
                        observerHasHistory: profiles?.observerHasHistory == true)
                    if let clear, generation != nil {
                        let checked = review.journalMeasurement(measurement)
                        result.emptyPending = checked.reviewedEmpty(in: clear.pendingCategories,
                            historyComplete: !messages.incomplete, profilesComplete: profiles?.incomplete == false && !legacy.incomplete,
                            verifiedMessageBytes: postboxRead ? messages.bytes : nil, linkedMessageBytes: conversationMedia.ownerBytes,
                            unavailableMessageBytes: conversationMedia.unavailableBytes,
                            capturedMediaEmpty: attachments?.verifiedEmpty == true,
                            standaloneMediaEmpty: attachments?.verifiedEmpty == true && restoredMedia.isEmpty &&
                                (restored?.footprint.media ?? 0) == 0 && legacyUsage?.media == 0,
                            linkedMediaEmpty: conversationMedia.bytes == 0 && (postboxRead || checked.recoveredMediaBytes == 0),
                            verifiedProfilesEmpty: profiles?.bytes == 0 && profiles?.observerHasHistory == false && legacyUsage?.profiles == 0 &&
                                (restored?.footprint.profiles ?? 0) == 0)
                    }
                    if result.incomplete || messages.incomplete || profiles?.incomplete != false || !review.capturedComplete ||
                        legacyUsage?.media == nil { measurement.incomplete = true }
                    self.selection = StorageSelection(messages: messages, conversationMedia: conversationMedia, restored: restored, restoredMedia: restoredMedia, profiles: profiles, attachments: attachments, review: review, events: events, generation: generation, clear: clear, emptyPending: result.emptyPending)
                    result.captureStatus = messages.captureStatus
                    result.measurement = review.display(measurement)
                    self.storageValue.set(result)
                })
            }
        }
    }

    private func completeScan(_ token: Atomic<Bool>) {
        guard self.scan === token else { return }
        self.scan = nil
        if self.pendingScan {
            self.pendingScan = false
            self.refreshStorage()
        }
    }

    // A confirmed transfer holds this observer until its last mutation.
    // A revoke/regrant cannot silently resume the original confirmation.
    private func observeAccess(_ ticket: UUID, lease: WriteLease, begin: @escaping () -> Void) {
        let permission = lease.access
        let _ = permission.observe(self.accountAccess).startStandalone(next: { allowed in
            guard allowed, permission.allowed, self.visible, self.generation == ticket else {
                permission.receive(false)
                if self.generation == ticket { self.busy = false }
                return
            }
            begin()
        })
    }

    func confirmRecovery(from page: ViewController) {
        guard !self.busy, !Self.writing.contains(self.peer), let recovery = self.recovery else { return }
        self.page = page
        let ticket = self.beginRequest(importing: true)
        self.admitted(ticket) { owner in
            let preview: PersonalSettingsArchive.ImportPreview?
            var text: String
            if recovery.finishOnly {
                preview = nil
                text = owner.ru ? "Завершить импорт и убрать запись о прерывании? Данные не изменятся." : "Finish the import and remove the interruption notice? Your data will stay as it is."
            } else {
                guard let values = PersonalSettingsArchive.ImportPreview.recovery(recovery.receipt,
                    recordId: owner.context.account.id.int64, account: owner.peer) else { owner.failed(); return }
                preview = values
                text = owner.ru
                    ? "Повторно применить настройки последнего импорта (\(values.keys.count))? Это заменит более поздние изменения этих настроек. Папки и метки сохранятся."
                    : "Reapply the last imported settings (\(values.keys.count))? This will replace later edits to those settings. Folders and tags will stay as they are."
                if values.replacesUnknownStyle {
                    text += owner.ru ? "\nНеизвестный стиль текста будет заменён." : "\nThis will replace an unknown text style."
                }
            }
            let confirm = recovery.finishOnly ? (owner.ru ? "Завершить" : "Finish") : (owner.ru ? "Применить" : "Apply")
            owner.alert(text, confirm: confirm) { [weak owner] in
                owner?.admitted(ticket) { current in
                    guard let lease = WriteLease(current.peer, ownsArchive: current.requestAccess) else { return }
                    current.busy = true
                    _ = current.scan?.swap(false)
                    current.observeAccess(ticket, lease: lease) {
                        current.recover(ticket, lease: lease, recovery: recovery, preview: preview)
                    }
                }
            }
        }
    }

    private func recover(_ ticket: UUID, lease: WriteLease, recovery: Recovery, preview: PersonalSettingsArchive.ImportPreview?) {
        let owner = Self.identity(self.context.account)
        let status = self.context.account.personalImportStatus(allowed: { lease.access.allowed })
        let _ = (status |> deliverOnMainQueue).startStandalone(next: { status in
            guard status == .committed(recovery.receipt), lease.access.allowed, self.generation == ticket, self.visible else {
                self.refreshStorage()
                self.admitted(ticket) { $0.failed() }
                return
            }
            Queue.concurrentDefaultQueue().async {
                do {
                    let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                    let journal = try DocumentImportJournal.existingSettings(owner: owner, base: base)
                    guard lease.access.allowed, DocumentImportJournal.canTransfer(owner: owner, base: base),
                          try journal?.pending() == recovery.pending else { throw DocumentImportJournal.Failure.stale }
                    Queue.mainQueue().async {
                        let allowed = { lease.access.allowed && self.generation == ticket && self.visible }
                        let installed: Bool
                        if let preview {
                            installed = preview.install(committed: true, account: self.peer, allowed: allowed)
                            if lease.access.allowed { self.refreshSettings(keys: preview.keys) }
                        } else {
                            installed = recovery.finishOnly && allowed() &&
                                Storage.verify(status, account: self.peer, pending: recovery.pending) == .matching
                        }
                        guard installed else {
                            self.refreshStorage()
                            self.admitted(ticket) { $0.failed() }
                            return
                        }
                        self.finish(ticket, lease: lease, journal: journal, marker: recovery.pending, receipt: recovery.receipt)
                    }
                } catch {
                    Queue.mainQueue().async {
                        self.refreshStorage()
                        self.admitted(ticket) { $0.failed() }
                    }
                }
            }
        })
    }

    static func categoryNames(_ categories: Set<String>, russian ru: Bool) -> String {
        return [
            categories.contains("profiles") ? (ru ? "История профилей" : "Profile History") : nil,
            categories.contains("media") ? (ru ? "Восстановленные медиа" : "Recovered Media") : nil,
            categories.contains("capturedMedia") ? (ru ? "Проверенные вложения" : "Verified attachments") : nil,
            categories.contains("linkedAttachments") ? (ru ? "Вложения копий переписок" : "Saved conversation attachments") : nil,
            categories.contains("messages") ? (ru ? "История сообщений" : "Message History") : nil,
            categories.contains("verifiedMessages") ? (ru ? "Проверенные записи истории" : "Verified history entries") : nil,
            categories.contains("unlinkedMessages") ? (ru ? "История без связанных копий" : "History excluding linked copies") : nil,
            categories.contains("unlinkedEntries") ? (ru ? "Записи без вложений" : "Entries without attachments") : nil,
            categories.contains("unlinkedMedia") ? (ru ? "Медиа вне копий переписок" : "Media outside saved conversations") : nil,
            categories.contains("verifiedMedia") ? (ru ? "Проверенные медиа" : "Verified media") : nil,
            categories.contains("verifiedProfiles") ? (ru ? "Проверенные записи профилей" : "Verified profile entries") : nil
        ].compactMap { $0 }.joined(separator: ", ")
    }

    func confirmEmptyClear(from page: ViewController) {
        guard let selection = self.selection, !selection.emptyPending.isEmpty else { return }
        self.confirmHistoryCleanup(from: page, categories: selection.emptyPending, finishOnly: true)
    }

    func confirmDismissClear(from page: ViewController) {
        guard let selection = self.selection, let pending = selection.clear?.pendingCategories,
              pending != selection.emptyPending else { return }
        self.confirmHistoryCleanup(from: page, categories: pending, finishOnly: true, dismissing: true)
    }

    func confirmHistoryCleanup(from page: ViewController, categories: Set<String>, finishOnly: Bool = false,
                               copiesOnly: Bool = false, dismissing: Bool = false) {
        guard !self.busy, self.storageVisible, !Self.writing.contains(self.peer),
              let selection = self.selection else { return }
        guard !dismissing || (finishOnly && categories == selection.clear?.pendingCategories),
              !finishOnly || (selection.clear != nil && (dismissing || categories == selection.emptyPending)) else { return }
        guard !categories.isEmpty, finishOnly || categories.isSubset(of: ["messages", "profiles", "media"]),
              !copiesOnly || (!finishOnly && categories == ["messages"]) else { return }
        self.page = page
        let ticket = self.beginRequest()
        self.admitted(ticket) { [weak page] owner in
            guard let page, owner.page === page, owner.selection?.messages === selection.messages else { return }
            let ru = owner.ru
            guard let token = selection.generation,
                  token == jerkgramLegacyProfileHistoryToken(account: owner.context.account) else {
                owner.refreshStorage()
                owner.alert(ru ? "Операция не завершена. Попробуйте ещё раз." : "The operation did not finish. Please try again.")
                return
            }
            let events = selection.events
            let subset = !finishOnly && categories.contains("messages") ? selection.messages.verifiedMessagesOnly : nil
            let plan = finishOnly ? JerkgramLocalStorageMeasurement.ClearPlan(selected: categories) :
                selection.review.clearPlan(requested: categories, copiesOnly: copiesOnly)
            let copies = selection.conversationMedia
            let paired = !finishOnly && !plan.clearsCopies && copies.ownerBytes > copies.unavailableBytes &&
                !categories.isDisjoint(with: ["messages", "media"])
            let pairingNote = ru
                ? "Копия переписки и её вложения хранятся вместе. Чтобы удалить их, выберите «История сообщений» и «Восстановленные медиа»."
                : "Saved conversations and their attachments are kept together. To delete them, select both Message History and Recovered Media."
            let selected = plan.selected
            guard !plan.stale, !selected.isEmpty else {
                owner.refreshStorage()
                if paired && !plan.stale {
                    owner.alert(pairingNote)
                    return
                }
                owner.alert(ru ? "Список доступных данных изменился. Проверьте обновлённый объём перед удалением." : "The available data changed. Check the refreshed sizes before deleting.")
                return
            }
            let names = Self.categoryNames(selected, russian: ru)
            let messages = selected.contains("messages") || selected.contains("verifiedMessages")
            let profiles = selected.contains("profiles")
            let media = selected.contains("media") || selected.contains("capturedMedia")
            let verified = selected.contains("verifiedMessages") ? subset : nil
            let onlySubset = selected == ["verifiedMessages"]
            let reviewedMessages = verified ?? selection.messages
            let preserving = plan.clearsCopies ? copies.unavailable : copies.owners
            let journalCategories = plan.journalCategories
            guard finishOnly || !selected.contains("verifiedMessages") || verified != nil else { return }
            var text: String
            if dismissing && selection.clear?.includesPendingProfiles == true {
                text = ru
                    ? "Закрыть уведомление о прерванной очистке (\(names))? Это не отменит уже подтверждённое удаление истории профилей. Оно может завершиться при следующем запуске. До этого перенос профилей может быть недоступен."
                    : "Dismiss the interrupted clear notice (\(names))? This will not cancel a confirmed profile history deletion. It may finish at the next launch. Profile transfers may be unavailable until then."
            } else if dismissing {
                text = ru
                    ? "Закрыть уведомление о прерванной очистке (\(names))? Это действие не удалит данные и не восстановит то, что уже удалено."
                    : "Dismiss the interrupted clear notice (\(names))? This action will not delete data or restore anything already deleted."
            } else if finishOnly {
                text = ru ? "При проверке выбранные категории были пусты: \(names). Завершить запись о прерванной очистке? Данные не удаляются." : "These categories were empty when checked: \(names). Finish the interrupted clear record? No data will be deleted."
            } else if onlySubset {
                let size = owner.strings.byteCount(plan.messageBytes)
                let warning = !plan.limited.isEmpty ? (ru ? "Часть данных проверить не удалось. " : "Some data could not be verified. ") : ""
                text = warning + (ru
                    ? "Удалить только проверенные локальные копии сообщений и историю правок (\(size))? Остальные записи, файлы и сообщения на сервере останутся."
                    : "Delete only verified local message copies and edit history (\(size))? Other records, files and server messages will remain.")
            } else if !plan.limited.isEmpty {
                let limited = Self.categoryNames(plan.limited, russian: ru)
                text = ru
                    ? "Удалить только проверенные локальные данные (\(names))?\n\nЧасть данных останется на устройстве (\(limited)). Сообщения в Telegram сохранятся."
                    : "Delete only verified local data (\(names))?\n\nSome data will remain on this device (\(limited)). Telegram messages will be kept."
            } else {
                text = (ru ? "Очистить локальные данные Jerkgram: " : "Clear local Jerkgram data: ") + names +
                (ru ? "? Будут очищены выбранные записи в хранилищах, охваченных этой операцией. Обычные сообщения на сервере не удаляются. Копии в других хранилищах, резервных копиях и экспортированных файлах могут остаться. Физическое стирание не гарантируется." : "? This clears selected records in the stores covered by this operation. Ordinary server messages are not deleted. Copies in other stores, backups and exported files may remain. Physical erasure is not guaranteed.")
            }
            if !finishOnly && !onlySubset {
                var totals = [String]()
                if messages { totals.append((ru ? "История сообщений · " : "Message history · ") + owner.strings.byteCount(plan.messageBytes)) }
                if media { totals.append((ru ? "Медиа · " : "Media · ") + owner.strings.byteCount(plan.mediaBytes)) }
                if !totals.isEmpty { text += "\n\n" + totals.joined(separator: "\n") }
            }
            if paired { text += "\n\n" + pairingNote }
            let confirm = TextAlertAction(type: finishOnly ? .defaultAction : .destructiveAction, title: finishOnly ? owner.data.strings.Common_OK : owner.data.strings.Common_Delete, action: { [weak owner] in
                guard let owner, owner.generation == ticket, owner.storageVisible, owner.visible, !owner.busy,
                      owner.selection?.messages === selection.messages, let lease = WriteLease(owner.peer, ownsArchive: owner.requestAccess) else { return }
                owner.busy = true
                owner.cleanupLease = lease
                owner.observeAccess(ticket, lease: lease) {
                    let account = owner.context.account
                    let allowed = { lease.access.allowed }
                    guard owner.selection?.messages === selection.messages, owner.storageVisible,
                          let parent = owner.page?.viewIfLoaded else {
                        owner.busy = false
                        return
                    }
                    owner.cleaningValue.set(true)
                    let progress = JerkgramStorageClearProgressView(in: parent, presentationData: owner.data)
                    owner.clearProgress = progress
                    let stages = 3 + [media, profiles, messages].filter { $0 }.count
                    var finishedStages = 0
                    func advance() {
                        guard owner.clearProgress === progress, owner.generation == ticket else { return }
                        finishedStages += 1
                        progress.setClearProgress(completed: finishedStages, stages: stages)
                    }
                    func completed(_ complete: Bool, failure: String? = nil) {
                        guard owner.clearProgress === progress else { return }
                        progress.finish(completed: complete)
                        owner.clearProgress = nil
                        owner.busy = false
                        owner.cleaningValue.set(false)
                        owner.refreshStorage()
                        if !complete && allowed() && owner.generation == ticket {
                            let message = failure ?? (ru ? "Операция не завершена. Попробуйте ещё раз." : "The operation did not finish. Please try again.")
                            owner.page?.present(textAlertController(context: owner.context, title: nil, text: message,
                                actions: [TextAlertAction(type: .defaultAction, title: owner.data.strings.Common_OK, action: {})]), in: .window(.root))
                        }
                    }
                    let identity = Self.identity(account)
                    let removal = DocumentMessageHistory.Removal(messages: selected.contains("messages"), profiles: profiles, media: selected.contains("media"))
                    func perform(_ journal: DocumentImportJournal, _ operation: DocumentImportJournal.Clear,
                                 explicit: JerkgramConversationMediaSelection.Removal?) {
                        guard allowed(), token == jerkgramLegacyProfileHistoryToken(account: account),
                              owner.storageVisible, owner.generation == ticket,
                              owner.selection?.messages === selection.messages else { completed(false); return }
                        advance() // confirmed event rewrite
                        // Only the confirmed observer clear can advance the
                        // generation. Never reacquire a replacement account.
                        func clearMessages(_ generation: JerkgramLegacyProfileHistoryToken?) {
                            guard let generation else { completed(false); return }
                            if profiles { advance() }
                            let current = { allowed() && generation == jerkgramLegacyProfileHistoryToken(account: account) }
                            func clearImportedHistory(_ complete: Bool) {
                                guard complete, current() else { completed(false); return }
                                if messages { advance() }
                                Queue.concurrentDefaultQueue().async {
                                    do {
                                        if plan.touchesDocuments, let review = selection.restored {
                                            try Self.historyStore(account).clear(review, categories: removal, allowed: current)
                                        }
                                        try journal.finishClear(operation, allowed: current)
                                        Queue.mainQueue().async { completed(current()) }
                                    } catch {
                                        Queue.mainQueue().async { completed(false) }
                                    }
                                }
                            }
                            guard current() else { completed(false); return }
                            guard messages, reviewedMessages.bytes > 0 else { clearImportedHistory(true); return }
                            let work = account.jerkgramReviewMessages(removing: reviewedMessages, preserving: preserving, allowed: current, pageCommitted: { [weak progress] in
                                Queue.mainQueue().async { [weak progress] in
                                    guard let progress, owner.clearProgress === progress, owner.generation == ticket else { return }
                                    progress.recordClearPage()
                                }
                            })
                            |> map { !$0.incomplete }
                            |> then(.single(false))
                            |> take(1)
                            |> deliverOnMainQueue
                            let _ = work.startStandalone(next: clearImportedHistory)
                        }
                        func clearProfiles(_ previous: Bool) {
                            guard previous && allowed(), token == jerkgramLegacyProfileHistoryToken(account: account) else {
                                completed(false)
                                return
                            }
                            if media { advance() }
                            if profiles, let records = selection.profiles, records.observerHasHistory || records.bytes > 0 {
                                jerkgramClearReviewedProfiles(account, selection: records, allowed: allowed, completion: clearMessages)
                            } else {
                                clearMessages(token)
                            }
                        }
                        func clearRestoredMedia(_ previous: Bool) {
                            guard previous && selected.contains("media") && !selection.restoredMedia.isEmpty else { clearProfiles(previous); return }
                            guard token == jerkgramLegacyProfileHistoryToken(account: account) else { completed(false); return }
                            let store = Self.historyStore(account).media
                            Queue.concurrentDefaultQueue().async {
                                let ok = (try? store.remove(selection.restoredMedia, allowed: {
                                    allowed() && token == jerkgramLegacyProfileHistoryToken(account: account)
                                })) != nil
                                Queue.mainQueue().async { clearProfiles(ok) }
                            }
                        }
                        func clearCapturedMedia(_ previous: Bool) {
                            guard previous else { completed(false); return }
                            if media, let attachments = selection.attachments, attachments.bytes > 0 {
                                jerkgramClearReviewedAttachments(account, selection: attachments, allowed: allowed, completion: clearRestoredMedia)
                            } else {
                                clearRestoredMedia(true)
                            }
                        }
                        if let explicit { explicit.apply(completion: clearCapturedMedia) }
                        else { clearCapturedMedia(true) }
                    }
                    let current = { allowed() && token == jerkgramLegacyProfileHistoryToken(account: account) }
                    let needsExplicit = messages && !finishOnly && (copies.hasMissingCopies || (plan.clearsCopies && copies.bytes > 0))
                    let prepare: Signal<JerkgramConversationMediaSelection.Removal?, NoError> = needsExplicit
                        ? copies.prepareRemoval(account: account, includeMedia: plan.clearsCopies, allowed: current) : .single(nil)
                    let journalQueue = Queue(name: "Jerkgram.Storage.Clear", qos: .utility)
                    let _ = (prepare |> take(1) |> deliverOn(journalQueue)).startStandalone(next: { explicit in
                        do {
                            guard current(), !needsExplicit || explicit != nil else { throw DocumentImportJournal.Failure.stale }
                            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                                   appropriateFor: nil, create: true)
                            if dismissing {
                                guard let expected = selection.clear else { throw DocumentImportJournal.Failure.stale }
                                try DocumentImportJournal.dismissClear(owner: identity, base: base, expected: expected, allowed: {
                                    current() && (!expected.includesPendingProfiles || token.canDismissProfileClearNotice)
                                })
                                Queue.mainQueue().async { completed(current()) }
                                return
                            }
                            if finishOnly {
                                // Recheck the exact journal generation. Never replay a
                                // deletion against data written since the empty review.
                                let (journal, operation) = try DocumentImportJournal.beginClear(owner: identity, base: base,
                                    selecting: categories, replacing: selection.clear, allowed: current)
                                try journal.finishClear(operation, allowed: current)
                                Queue.mainQueue().async { completed(current()) }
                                return
                            }
                            let rewrite: ((() -> Bool) throws -> Void)?
                            if !plan.touchesDocuments {
                                rewrite = nil
                            } else {
                                guard let events else { throw DocumentImportJournal.Failure.stale }
                                rewrite = try events.prepare(owner: identity, categories: removal, allowed: current)
                            }
                            let (journal, operation) = try DocumentImportJournal.beginClear(owner: identity, base: base,
                                selecting: journalCategories, replacing: selection.clear, allowed: current)
                            Queue.mainQueue().async { advance() } // journal is durable
                            try rewrite?(current)
                            guard current() else { throw DocumentImportJournal.Failure.stale }
                            Queue.mainQueue().async { perform(journal, operation, explicit: explicit) }
                        } catch is DocumentHistoryStore.LegacyReview.ReplacementTooLarge {
                            Queue.mainQueue().async {
                                completed(false, failure: ru
                                    ? "Очистка не началась. Чтобы сохранить остальные данные, нужен журнал больше 64 МиБ. Измените выбор категорий. Все данные сохранены."
                                    : "The clear did not start. Keeping the remaining data would exceed the 64 MiB history file limit. Change the selected categories. All data was kept.")
                            }
                        } catch {
                            Queue.mainQueue().async { completed(false) }
                        }
                    })
                }
            })
            var actions = [TextAlertAction(type: .genericAction, title: owner.data.strings.Common_Cancel, action: {})]
            if categories == ["messages"], verified == nil, subset != nil,
               (selection.review.legacyUsage?.messages ?? 0) > 0 || selection.review.importedMessageBytes > 0 {
                actions.append(TextAlertAction(type: .genericAction, title: ru ? "Только копии и правки…" : "Copies and edits only…", action: { [weak owner, weak page] in
                    guard let owner, let page, owner.page === page, owner.generation == ticket,
                          owner.selection?.messages === selection.messages else { return }
                    owner.confirmHistoryCleanup(from: page, categories: categories, copiesOnly: true)
                }))
            }
            actions.append(confirm)
            page.present(textAlertController(context: owner.context, title: finishOnly ? "Jerkgram" : (ru ? "Удаление локальных данных" : "Delete Local Data"), text: text,
                actions: actions, actionLayout: actions.count > 2 ? .vertical : .horizontal), in: .window(.root))
        }
    }

    func confirmCleanup(from page: ViewController) {
        guard !self.busy, !Self.writing.contains(self.peer), let (journal, preview) = self.scratch else { return }
        self.page = page
        let ticket = self.beginRequest()
        self.admitted(ticket) { owner in
            var text = owner.ru
                ? "Удалить временные файлы импорта старше суток (\(owner.strings.byteCount(preview.bytes)))? Настройки и запись о прерванном импорте сохранятся."
                : "Remove temporary import files older than one day (\(owner.strings.byteCount(preview.bytes)))? Settings and the interrupted import marker will be kept."
            if preview.hasMore {
                text += owner.ru ? " Остальные файлы можно будет удалить после повторной проверки и подтверждения." : "Remaining files require another review and confirmation."
            }
            owner.alert(text, confirm: owner.ru ? "Очистить" : "Clear") { [weak owner] in
                owner?.admitted(ticket) { current in
                    guard let lease = WriteLease(current.peer, ownsArchive: current.requestAccess) else { return }
                    current.busy = true
                    _ = current.scan?.swap(false)
                    current.observeAccess(ticket, lease: lease) {
                        Queue.concurrentDefaultQueue().async {
                            let result = try? journal.reclaim(preview, allowed: { lease.access.allowed })
                            Queue.mainQueue().async {
                                withExtendedLifetime(lease) {}
                                current.refreshStorage()
                                current.admitted(ticket) { page in
                                    guard let result else {
                                        page.alert(page.ru ? "Не удалось очистить временные файлы. Проверьте доступ и повторите попытку." : "Could not clear temporary files. Check access and try again.")
                                        return
                                    }
                                    var message = page.ru ? "Удалено: \(page.strings.byteCount(result.reclaimedBytes))." : "Removed \(page.strings.byteCount(result.reclaimedBytes))."
                                    if result.incomplete { message += page.ru ? " Часть файлов пропущена." : " Some files were skipped." }
                                    page.alert(message)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // AlertScreen invokes the action before it starts dismissing. Wait for
    // dismissal, including keyboard activation, and accept only one action.
    private func exportDialog(_ ticket: UUID, title: String, text: String, actions: [TextAlertAction]) {
        var selected: (() -> Void)?
        let choices = actions.map { action in
            TextAlertAction(type: action.type, title: action.title, action: {
                if selected == nil { selected = action.action }
            })
        }
        let dialog = textAlertController(context: self.context, title: title, text: text, actions: choices, actionLayout: .vertical)
        guard let screen = dialog as? AlertScreen else { self.exportFailed(); return }
        screen.dismissed = { [weak self, weak screen] outside in
            guard !outside, let self, self.generation == ticket, let action = selected else { return }
            selected = nil
            self.afterDismissal(screen, ticket: ticket, remaining: 100, action: action)
        }
        self.page?.present(dialog, in: .window(.root))
    }

    private func afterDismissal(_ dialog: ViewController?, ticket: UUID, remaining: Int, action: @escaping () -> Void) {
        // The native callback fires just before super.dismiss removes the host.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak dialog] in
            guard let self, self.generation == ticket, self.visible else { return }
            if dialog?.viewIfLoaded?.window == nil {
                action()
            } else if remaining > 0 {
                self.afterDismissal(dialog, ticket: ticket, remaining: remaining - 1, action: action)
            }
        }
    }

    private func chooseProtection(_ ticket: UUID) {
        let title = self.data.strings.jerkgram.exportArchive
        let text = self.ru ? "Рекомендуется зашифрованная копия с отдельным кодом восстановления. Совместимый архив без шифрования может содержать личную историю и медиа. Очистка внутри приложения не удаляет экспортированные копии." : "An encrypted copy with a separate recovery code is recommended. A compatible unencrypted archive may contain private history and media. Clearing in the app does not remove exported copies."
        self.exportDialog(ticket, title: title, text: text, actions: [
            TextAlertAction(type: .genericAction, title: self.data.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .defaultAction, title: self.ru ? "Зашифрованный архив" : "Encrypted archive", action: { [weak self] in
                self?.admitted(ticket, presentationOnly: true) { $0.confirmCode(ticket, code: DocumentRecoveryCode()) }
            }),
            TextAlertAction(type: .defaultAction, title: self.ru ? "Без шифрования" : "Unencrypted", action: { [weak self] in
                self?.admitted(ticket) { $0.prepareExport(ticket, code: nil) }
            })
        ])
    }

    private func confirmCode(_ ticket: UUID, code: DocumentRecoveryCode) {
        let title = self.ru ? "Код восстановления архива" : "Archive recovery code"
        let text = (self.ru ? "Сохраните код отдельно от архива. Без него восстановить эту экспортированную копию невозможно. Jerkgram не сохраняет код.\n\n" : "Save this code separately from the archive. This exported copy cannot be recovered without it. Jerkgram does not store the code.\n\n") + code.value
        self.exportDialog(ticket, title: title, text: text, actions: [
            TextAlertAction(type: .genericAction, title: self.data.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .defaultAction, title: self.ru ? "Копировать код" : "Copy code", action: { [weak self] in
                self?.admitted(ticket, presentationOnly: true) { owner in
                    UIPasteboard.general.setItems([["public.utf8-plain-text": code.value]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                    owner.confirmCode(ticket, code: code)
                }
            }),
            TextAlertAction(type: .defaultAction, title: self.ru ? "Код сохранён, экспорт" : "Saved code, export", action: { [weak self] in
                self?.admitted(ticket) { $0.prepareExport(ticket, code: code) }
            })
        ])
    }

    private func pendingClearError() {
        self.busy = false
        self.refreshStorage()
        self.alert(self.ru
            ? "Предыдущая очистка не завершена или её состояние недоступно. Сначала проверьте раздел Данные и резервные копии; архив не должен восстановить удаляемые данные."
            : "A previous clear is incomplete or its state is unavailable. Check Data & Backup first; the archive must not restore data being cleared.")
    }

    private func exportFailed(busy: Bool = false, staging: Bool = false) {
        self.busy = false
        guard self.visible else { return }
        let strings = self.data.strings
        let text: String
        if busy {
            text = self.ru ? "Не удалось начать экспорт. Дождитесь окончания других операций с данными и повторите попытку."
                : "Could not start the export. Wait for other data operations to finish and try again."
        } else if staging {
            text = self.ru ? "Не удалось зарегистрировать временную папку экспорта." : "Could not register the export staging directory."
        } else {
            text = strings.jerkgram.archiveErrorGeneric
        }
        self.page?.present(textAlertController(context: self.context, title: strings.jerkgram.exportArchive,
            text: text, actions: [TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})]), in: .window(.root))
    }

    private func prepareExport(_ ticket: UUID, code: DocumentRecoveryCode?) {
        let access = ConfirmationAccess(ownsArchive: self.requestAccess)
        self.busy = true
        let _ = access.observe(self.accountAccess).startStandalone(next: { [weak self] allowed in
            guard let self, self.generation == ticket else { return }
            guard allowed else { self.busy = false; return }
            self.acquireExport(ticket, code: code, access: access, remaining: 24)
        })
    }

    // Only acquiring the account is retriable. Keep the same revocable
    // confirmation throughout the wait and never restart an export or a write.
    private func acquireExport(_ ticket: UUID, code: DocumentRecoveryCode?, access: ConfirmationAccess, remaining: Int) {
        guard self.generation == ticket else { return }
        guard self.visible, access.allowed else { self.busy = false; return }
        guard let lease = WriteLease(self.peer, access: access) else {
            guard remaining > 0 else { self.exportFailed(busy: true); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.acquireExport(ticket, code: code, access: access, remaining: remaining - 1)
            }
            return
        }
        let allowed = { [weak lease] in lease?.access.allowed == true }
        let result = self.context.account.exportPersonalOrganization(allowed: allowed)
        let _ = (result |> then(.single(nil)) |> take(1) |> deliverOnMainQueue).startStandalone(next: { [weak self] organization in
            guard let self, self.generation == ticket else { return }
            guard self.visible, allowed() else { self.busy = false; return }
            guard let organization else { self.exportFailed(); return }
            self.prepareCopy(ticket, code: code, organization: organization, lease: lease)
        })
    }

    // A previous page can lose permission while later pages are being
    // collected. Validate the final inventory, including restored media,
    // before Files sees the URL. The observer follows only this picker.
    private func presentExport(_ copy: PreparedDocumentExport, ticket: UUID, chats: Set<Int64>,
                               stillAllowed: @escaping () -> Bool) {
        let session = ConfirmationAccess(ownsArchive: self.requestAccess)
        let delivery = PreparedExportPresentation(interrupted: { [weak self] attempt in
            session.cancel()
            guard let self, self.generation == ticket, self.pendingExport === attempt else { return }
            self.pendingExport = nil
            self.exportFailed()
        })
        let access = combineLatest(self.accountAccess, self.context.account.jerkgramArchiveCopyAccess(chats: chats))
        |> map { owner, permissions in owner && permissions }
        let ready = session.observe(access, revoked: { [weak self, weak delivery] in
            DispatchQueue.main.async {
                guard let self, let delivery, self.pendingExport === delivery else { return }
                self.pendingExport = nil
                delivery.revoke()
            }
        })
        self.busy = true
        let _ = ready.startStandalone(next: { [weak self] permitted in
            guard let self, self.generation == ticket else { return }
            self.busy = false
            guard permitted, session.allowed, stillAllowed(), self.visible, let page = self.page else {
                session.cancel()
                self.exportFailed()
                return
            }
            self.pendingExport = delivery
            if !copy.requestPresentation(from: page, dark: self.data.theme.overallDarkAppearance,
                                         presentation: delivery, completion: { [weak self] _ in
                session.cancel()
                if self?.pendingExport === delivery { self?.pendingExport = nil }
            }) {
                self.pendingExport = nil
                session.cancel()
                self.exportFailed()
            }
        })
    }

    private func prepareCopy(_ ticket: UUID, code: DocumentRecoveryCode?, organization: PersonalOrganizationExport, lease: WriteLease) {
        let account = self.context.account
        let token = jerkgramLegacyProfileHistoryToken(account: account)
        let allowed = { lease.access.allowed && token != nil && token == jerkgramLegacyProfileHistoryToken(account: account) }
        Queue.concurrentDefaultQueue().async { [weak self] in
            func finish(_ copy: PreparedDocumentExport?, stagingFailed: Bool = false, chats: Set<Int64> = []) {
                Queue.mainQueue().async { [weak self] in
                    self?.admitted(ticket) { owner in
                        guard lease.access.allowed else { return }
                        guard allowed(), let copy else {
                            owner.exportFailed(staging: stagingFailed)
                            return
                        }
                        owner.presentExport(copy, ticket: ticket, chats: chats, stillAllowed: allowed)
                    }
                }
            }

            guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  DocumentImportJournal.canTransfer(owner: Self.identity(account), base: base) else {
                Queue.mainQueue().async { [weak self] in self?.admitted(ticket) { $0.pendingClearError() } }
                return
            }
            let id = account.peerId.toInt64()
            let snapshot = PersonalSettingsArchive.capture(id, record: account.id.int64)
            guard allowed(), !snapshot.unreadableSettings,
                  let profiles = JerkgramPortableProfiles.capture(account, allowed: allowed),
                  let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.resolvingSymlinksInPath()
            else { finish(nil); return }
            let store = Self.historyStore(account)
            let values: PersonalSettingsArchive
            let restored: [DocumentArchiveMedia.Stored]
            let history: DocumentMessageHistory
            do {
                values = try snapshot.forExport(organization)
                restored = try store.media.review(allowed: allowed)
                var references = [String: DocumentMessageHistory.Event]()
                for stored in restored where !stored.receipt.file.isCanonical {
                    guard allowed(), let event = try? stored.receipt.file.event(),
                          references.updateValue(event, forKey: stored.receipt.file.path) == nil else { finish(nil); return }
                }
                history = try store.export(legacyRoot: root, media: references, allowed: allowed)
            } catch {
                finish(nil)
                return
            }
            let database: DocumentProfileHistory.Source?
            if let source = account.jerkgramProfileArchive, source.needsExport {
                database = .init { emit in try source.export(allowed: allowed, emit: emit) }
            } else {
                database = nil
            }
            var attachments: [JerkgramArchiveAttachment] = []
            func prepare(_ complete: Bool) {
                guard complete, allowed(), snapshot == PersonalSettingsArchive.capture(id, record: account.id.int64) else { finish(nil); return }
                do {
                    let copy = try values.exportCopy(profiles: profiles, history: history,
                        database: database, attachments: attachments, restored: restored, recoveryCode: code, cancelled: { !allowed() })
                    finish(copy, chats: history.copyChatPeerIds)
                } catch PersonalSettingsArchive.ExportFailure.staging {
                    finish(nil, stagingFailed: true)
                } catch {
                    finish(nil)
                }
            }
            var remainingBytes = DocumentArchiveReader.byteLimit
            let work = account.jerkgramExportMessages(allowed: allowed) { message, attribute, files in
                do {
                    try history.collect(message, attribute)
                    for attachment in files {
                        guard allowed(), attachments.count < DocumentArchiveReader.fileLimit, attachment.bytes <= remainingBytes else { return false }
                        attachments.append(attachment)
                        remainingBytes -= attachment.bytes
                    }
                    return true
                } catch { return false }
            }
            let _ = work.startStandalone(next: prepare)
        }
    }

    private func requestCode(_ ticket: UUID) -> Signal<String?, NoError> {
        return Signal { [weak self] subscriber in
            guard let self, self.generation == ticket, self.visible, let page = self.page else {
                subscriber.putCompletion()
                return EmptyDisposable
            }
            let alert = UIAlertController(title: self.ru ? "Код восстановления" : "Recovery code",
                message: self.ru ? "Введите сохранённый код этого архива." : "Enter the saved code for this archive.", preferredStyle: .alert)
            alert.addTextField { field in
                field.isSecureTextEntry = true
                field.autocorrectionType = .no
                field.autocapitalizationType = .none
            }
            alert.addAction(UIAlertAction(title: self.data.strings.Common_Cancel, style: .cancel) { _ in
                subscriber.putNext(nil)
                subscriber.putCompletion()
            })
            alert.addAction(UIAlertAction(title: self.ru ? "Открыть" : "Open", style: .default) { [weak alert] _ in
                subscriber.putNext(alert?.textFields?.first?.text)
                subscriber.putCompletion()
            })
            page.present(alert, animated: true)
            return ActionDisposable { [weak alert] in
                Queue.mainQueue().async { [weak alert] in
                    guard let alert, !alert.isBeingDismissed else { return }
                    alert.dismiss(animated: false)
                }
            }
        }
    }

    private func pick(_ ticket: UUID) {
        var decoded: DocumentArchiveReader.Contents?
        var original: PersonalOrganizationPreview?
        let selection = DocumentArchiveSelection(inspect: { [weak self] url in
            guard let self, self.generation == ticket else { return .complete() }
            self.busy = true
            let account = self.context.account
            typealias Result = (DocumentArchiveInspection, DocumentArchiveReader.Contents?, PersonalOrganizationPreview?)
            // The picker owns this read. Neither the access signal nor the
            // pending password prompt should keep the settings page alive.
            let requestCode = { [weak self] () -> Signal<String?, NoError> in
                guard let self else { return .complete() }
                return self.requestCode(ticket)
            }
            return Self.preflight(access: self.accountAccess, ownsArchive: self.requestAccess) { allowed -> Signal<Result, NoError> in
                return readDocumentArchiveCopy(url, settingsAccount: account.peerId.toInt64(), allowed: allowed, requestCode: {
                    guard allowed() else { return .complete() }
                    return requestCode()
                })
                |> mapToSignal { inspection, contents -> Signal<Result, NoError> in
                    guard allowed(), let contents else { return .single((inspection, nil, nil)) }
                    let values = contents.settings
                    guard values.hasOrganization else { return .single((inspection, contents, nil)) }
                    return account.personalOrganizationPreview(folders: values.localChatFolders, tags: values.localSavedTags, appearance: values.appearance, allowed: allowed)
                    |> map { (inspection, contents, $0) }
                }
            }
            |> map { inspection, values, preview in
                decoded = values
                original = preview
                return inspection
            }
        })
        guard let picker = selection.picker(theme: self.data.theme, completion: { [weak self] result in
            guard let self, self.generation == ticket else { return }
            self.reading = nil
            guard case let .inspected(inspection) = result else { self.busy = false; return }
            self.busy = true
            guard inspection != .cancelled else { self.busy = false; return }
            guard case .inventoryMatched = inspection, let contents = decoded else {
                self.admitted(ticket) { owner in
                    let strings = owner.data.strings.jerkgram
                    let text: String
                    switch inspection {
                    case .invalidRecoveryCode:
                        text = owner.ru ? "Неверный формат кода восстановления." : "Invalid recovery code format."
                    case .unsupportedVersion:
                        text = strings.archiveErrorInvalid
                    default:
                        text = strings.archiveErrorGeneric
                    }
                    owner.alert(text, title: strings.importArchive)
                }
                return
            }
            self.admitted(ticket) { owner in
                let values = contents.settings
                if values.hasOrganization && original == nil {
                    if values.localAppearance != nil {
                        owner.alert(owner.ru ? "Проверьте аккаунт, оформление, папки и метки. Изменения не внесены." : "Check the account, appearance, folders and tags. Nothing was changed.")
                        return
                    }
                    owner.alert(owner.ru ? "Проверьте аккаунт, лимиты папок и совместимость меток. Изменения не внесены." : "Check the account, Telegram folder limits and tag compatibility. Nothing was changed.")
                    return
                }
                if let original, original.exceedsTagLimit {
                    owner.alert(owner.ru ? "После объединения получилось бы \(original.projectedLinks) связей меток. Полный экспорт допускает до 10 000. Настройки, папки и метки не изменены." : "Merging would result in \(original.projectedLinks) tag links. Full export allows up to 10,000. No settings, folders or tags were changed.")
                    return
                }
                owner.busy = true
                owner.review(ticket, inspection: inspection, contents: contents, preview: original)
            }
        }) else { return }
        self.reading = selection
        self.page?.present(picker, in: .window(.root))
    }

    private func review(_ ticket: UUID, inspection: DocumentArchiveInspection, contents: DocumentArchiveReader.Contents, preview: PersonalOrganizationPreview?) {
        let values = contents.settings
        let token = jerkgramLegacyProfileHistoryToken(account: self.context.account)
        let identity = Self.identity(self.context.account)
        let allowed = self.requestAccess
        Queue.concurrentDefaultQueue().async { [weak self] in
            do {
                guard allowed() else { throw DocumentImportJournal.Failure.stale }
                let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                guard DocumentImportJournal.canTransfer(owner: identity, base: base) else {
                    Queue.mainQueue().async { [weak self] in self?.admitted(ticket) { $0.pendingClearError() } }
                    return
                }
                let journal = try DocumentImportJournal.settings(owner: identity, base: base)
                let previous = try journal.pending()
                let legacy = try DocumentImportJournal.legacyImport(owner: identity, base: base)
                Queue.mainQueue().async { [weak self] in
                    self?.admitted(ticket) { owner in
                        guard let original = values.review(record: identity.recordId) else {
                            owner.alert(owner.ru ? "Тип сохранённой настройки не поддерживается. Значения сохранены." : "A stored setting has an unsupported type. Values were kept.")
                            return
                        }
                        let needsHistory = (contents.history?.count ?? 0) > 0 || contents.media?.files.isEmpty == false
                            || contents.observer != nil || contents.profiles?.records.isEmpty == false
                        guard !needsHistory || token != nil,
                              contents.observer == nil || owner.context.account.jerkgramProfileArchive != nil else {
                            owner.failed()
                            return
                        }
                        let strings = owner.data.strings.jerkgram
                        var text = contents.importConfirmation(strings: strings, recovering: legacy != nil || previous != nil)
                        if values.winterV1 != nil {
                            text += owner.ru ? "\n\nАрхив заменит эффекты и украшения на устройстве и исключения этого аккаунта." : "\n\nThe archive replaces device effects and decorations and this account’s exceptions."
                        }
                        if contents.skippedHistory {
                            text += owner.ru ? "\nЧасть истории или вложений не поддерживается. Эти данные останутся только в исходном архиве." : "\nSome history or attachments cannot be restored. Keep the original archive for those records."
                        }
                        if original.replacesUnknownStyle {
                            text += owner.ru ? "\nТекущий стиль текста неизвестен этой версии. Заменить его стилем из файла?" : "\nThe current text style is unknown to this version. Replace it with the style in this file?"
                        }
                        if values.omittedPreferences > 0 {
                            text += owner.ru ? "\nОбщие и неподдерживаемые настройки будут пропущены (\(values.omittedPreferences))." : "\nGlobal and unsupported settings will be skipped (\(values.omittedPreferences))."
                        }
                        if values.localSavedTags != nil, let preview, preview.skipped > 0 {
                            text += "\n" + owner.strings.tagMerge(adding: preview.newTags, links: preview.newLinks, preserved: preview.preserved, skipped: preview.skipped)
                        }
                        if let previous, case let .inventoryMatched(_, _, _, digest) = inspection {
                            if previous.manifestSHA256 == digest {
                                text += owner.ru ? "\nЭтот файл уже выбирался. Проверьте текущие значения перед повторным применением." : "\nThis file was selected before. Check current values before reapplying."
                            } else {
                                text += owner.ru ? "\nПредыдущая операция относится к другому архиву. Подтверждение заменит только её запись, без автоматического отката." : "\nA different archive was previously selected. Confirming supersedes its marker without an automatic rollback."
                            }
                        }
                        owner.alert(text, title: strings.importArchive, confirm: strings.importSettings, action: { [weak owner] in
                            owner?.admitted(ticket) { current in
                                current.commit(ticket, journal: journal, previous: previous, legacy: legacy, inspection: inspection, contents: contents, token: token, original: original, preview: preview)
                            }
                        })
                    }
                }
            } catch {
                Queue.mainQueue().async { [weak self] in self?.admitted(ticket) { $0.failed() } }
            }
        }
    }

    private func commit(_ ticket: UUID, journal: DocumentImportJournal, previous: DocumentImportJournal.Intent?, legacy: DocumentImportJournal.Intent?, inspection: DocumentArchiveInspection, contents: DocumentArchiveReader.Contents, token: JerkgramLegacyProfileHistoryToken?, original: PersonalSettingsArchive.ImportPreview, preview: PersonalOrganizationPreview?) {
        let values = contents.settings
        let account = self.context.account
        let id = self.peer
        guard values.accountPeerId == id, let lease = WriteLease(id, ownsArchive: self.requestAccess) else { self.failed(); return }
        self.busy = true
        // A single grant spans the marker, Postbox and immediate defaults
        // verification. A stale confirmation can only open another review.
        self.observeAccess(ticket, lease: lease) {
            guard original.current() else {
                self.review(ticket, inspection: inspection, contents: contents, preview: preview)
                return
            }
            Queue.concurrentDefaultQueue().async {
                let base = journal.directory.deletingLastPathComponent()
                guard DocumentImportJournal.canTransfer(owner: journal.owner, base: base) else {
                    Queue.mainQueue().async { self.admitted(ticket) { $0.pendingClearError() } }
                    return
                }
                let marker: DocumentImportJournal.Intent?
                do {
                    guard try DocumentImportJournal.legacyImport(owner: journal.owner, base: base) == legacy else {
                        throw DocumentImportJournal.Failure.stale
                    }
                    var installProfiles: (() -> Bool)?
                    if let profiles = contents.profiles, !profiles.records.isEmpty {
                        guard let token, let apply = profiles.prepareInstall(for: account, token: token,
                            allowed: { lease.access.allowed }) else { throw DocumentImportJournal.Failure.stale }
                        installProfiles = apply
                    }
                    marker = try? journal.beginConfirmed(inspection, replacing: previous, allowed: { lease.access.allowed })
                    if marker != nil {
                        let current = {
                            lease.access.allowed && token != nil && token == jerkgramLegacyProfileHistoryToken(account: account)
                        }
                        if let input = contents.observer {
                            guard let observer = account.jerkgramProfileArchive else { throw DocumentProfileHistory.Failure.invalid }
                            try observer.restore(allowed: current) { append in
                                try input.read(allowed: current, append: append)
                            }
                        }
                        let store = Self.historyStore(account)
                        func publishHistory() throws {
                            if let history = contents.history, history.count > 0 {
                                try store.install(history, allowed: current)
                            }
                        }
                        if let media = contents.media, !media.files.isEmpty {
                            try store.media.install(media, allowed: current, beforePublish: publishHistory)
                        } else {
                            try publishHistory()
                        }
                        if let installProfiles, !installProfiles() { throw DocumentImportJournal.Failure.stale }
                    }
                } catch {
                    Queue.mainQueue().async {
                        self.refreshStorage()
                        self.admitted(ticket) { owner in
                            owner.alert(owner.ru ? "История изменилась или запись прервана. Проверьте данные и повторите импорт. Настройки не применены." : "History changed or writing was interrupted. Check your data and retry. Settings were not applied.")
                        }
                    }
                    return
                }
                Queue.mainQueue().async {
                    guard self.generation == ticket else { return }
                    guard lease.access.allowed, self.visible else {
                        self.busy = false
                        self.refreshStorage()
                        return
                    }
                    guard let marker, let digest = original.digest(operation: marker.operationId) else {
                        self.refreshStorage()
                        self.failed()
                        return
                    }
                    guard original.current() else {
                        self.refreshStorage()
                        self.review(ticket, inspection: inspection, contents: contents, preview: preview)
                        return
                    }
                    let commit = self.context.account.restorePersonalOrganization(preview, operation: marker.operationId,
                        manifestSHA256: marker.manifestSHA256, keys: original.keys, settingsValues: original.recoveryValues, settingsDigest: digest, allowed: { lease.access.allowed })
                    let _ = (commit |> deliverOnMainQueue).startStandalone(next: { receipt in
                        let (committed, installed) = Storage.install(receipt, for: marker, account: self.peer, preview: original) {
                            lease.access.allowed && self.generation == ticket && self.visible
                        }
                        if committed && values.settingsCount > 0 { self.refreshSettings(keys: original.keys) }
                        guard installed, let receipt else {
                            // Preserve the marker. Never revert a switch or
                            // silently retry a partially applied confirmation.
                            self.refreshStorage()
                            self.admitted(ticket) { page in
                                if committed {
                                    page.alert(page.ru ? "Операция в базе завершена. Проверьте настройки перед повтором." : "The database operation completed. Check settings before retrying.")
                                } else {
                                    page.alert(page.ru ? "Перенос прерван до применения настроек. Проверьте данные и выберите файл снова." : "Transfer stopped before applying settings. Check the data and select the file again.")
                                }
                            }
                            return
                        }
                        self.finish(ticket, lease: lease, journal: journal, marker: marker, receipt: receipt, legacy: legacy,
                                    skippedHistory: contents.skippedHistory, skippedTags: preview?.skipped ?? 0,
                                    skippedSettings: values.omittedPreferences)
                    })
                }
            }
        }
    }

    private func finish(_ ticket: UUID, lease: WriteLease, journal: DocumentImportJournal?, marker: DocumentImportJournal.Intent?, receipt: PersonalImportReceipt,
                        legacy: DocumentImportJournal.Intent? = nil, skippedHistory: Bool? = nil, skippedTags: Int = 0, skippedSettings: Int = 0) {
        let account = self.peer
        Queue.concurrentDefaultQueue().async {
            guard lease.access.allowed,
                  Storage.confirmDefaults(receipt, account: account),
                  lease.access.allowed else {
                Queue.mainQueue().async {
                    self.refreshStorage()
                    self.admitted(ticket) { page in
                        page.alert(page.ru ? "Не удалось подтвердить сохранение настроек. Проверьте их перед повтором." : "Could not verify the saved settings. Check them before retrying.")
                    }
                }
                return
            }
            guard let marker else {
                self.report(ticket, lease: lease, skippedHistory: skippedHistory, skippedTags: skippedTags, skippedSettings: skippedSettings, finished: true)
                return
            }
            do {
                guard let journal else { throw DocumentImportJournal.Failure.stale }
                let stores = marker.phase == .mutationStarted
                    ? try journal.advance(marker, to: .storesApplied, allowed: { lease.access.allowed })
                    : marker
                if let legacy, skippedHistory == false, skippedTags == 0, skippedSettings == 0,
                   legacy.manifestSHA256 == stores.manifestSHA256 {
                    try journal.finishLegacy(legacy, matching: stores, allowed: { lease.access.allowed })
                }
                try journal.finishSettings(stores, allowed: { lease.access.allowed })
                self.report(ticket, lease: lease, skippedHistory: skippedHistory, skippedTags: skippedTags, skippedSettings: skippedSettings, finished: true)
            } catch {
                self.report(ticket, lease: lease, skippedHistory: skippedHistory, skippedTags: skippedTags, skippedSettings: skippedSettings, finished: false)
            }
        }
    }

    private func refreshSettings(keys: [String]) {
        if keys.contains(WinterSettings.key) { WinterPreferences.shared.refresh() }
        if keys.contains("jerkgram.tabs.v1") {
            NotificationCenter.default.post(name: JerkgramTabs.changed, object: self.context.account.id.int64)
        }
        let context = self.context
        context.jerkgramGlass.refresh()
        context.account.jerkgramOptions.refresh()
        context.account.jerkgramOptions.retention.refresh()
        let id = context.account.jerkgramPreferenceId
        JerkgramGhostModePolicy.shared.reload(accountPeerId: id)
        context.account.refreshJerkgramPresence()
        NotificationCenter.default.post(name: Notification.Name("JerkgramSettingsDidImport"), object: nil,
            userInfo: ["accountPeerId": NSNumber(value: id)])
        (context as? JerkgramGroupVisibilityProviding)?.jerkgramGroupVisibility.refresh()
        JerkgramMemoryPreference.forContext(context).refresh()
        JerkgramMessageSecondsPreference.forContext(context).refresh()
        JerkgramOwnPhonePreference.preference(context)?.refresh()
        (context as? JerkgramSendStyleProviding)?.jerkgramSendStyle.refresh()
    }

    private func report(_ ticket: UUID, lease: WriteLease, skippedHistory: Bool?, skippedTags: Int, skippedSettings: Int, finished: Bool) {
        Queue.mainQueue().async {
            defer { withExtendedLifetime(lease) {} }
            self.refreshStorage()
            self.admitted(ticket) { page in
                if finished, skippedHistory == true || skippedTags > 0 || skippedSettings > 0 {
                    var text = page.ru ? "Поддерживаемые данные применены." : "Supported data applied."
                    if skippedHistory == true {
                        text += page.ru ? " Часть истории или вложений осталась в исходном архиве." : " Some history or attachments remain in the original archive."
                    }
                    if skippedTags > 0 {
                        text += page.ru ? "\nКаталог тегов добавлен, но \(skippedTags) связей с сообщениями пока недоступны. Откройте Избранное и повторите импорт исходного архива." : "\nTags were added, but \(skippedTags) message links are not available yet. Open Saved Messages and retry importing the original archive."
                    }
                    if skippedSettings > 0 {
                        text += page.ru ? "\nОбщие и неподдерживаемые настройки пропущены (\(skippedSettings))." : "\nGlobal and unsupported settings skipped (\(skippedSettings))."
                    }
                    page.alert(text)
                } else if finished, skippedHistory == nil {
                    page.alert(page.ru ? "Применение настроек подтверждено." : "Settings application verified.")
                } else if !finished {
                    page.alert(page.ru ? "Изменения применены. Запись об импорте не удалена." : "Changes applied. The import marker could not be removed.")
                }
            }
        }
    }
}
