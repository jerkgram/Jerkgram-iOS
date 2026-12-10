import Foundation
import UIKit
import CoreFoundation
import CryptoKit
import Display
import SwiftSignalKit
import TelegramCore
import Postbox
import TelegramPresentationData
import PresentationDataUtils
import AccountContext
import AlertUI
import LegacyMediaPickerUI
import JerkgramCore
import ZipArchive

private enum JerkgramArchivePortableImportError: Error {
    case savedTagsDeferred(Int)
    case pendingClear
}

private func jerkgramLocalizedArchiveError(_ error: Error, context: AccountContext) -> String {
    let strings = context.sharedContext.currentPresentationData.with { $0 }.strings.jerkgram
    if let portable = error as? JerkgramArchivePortableImportError {
        let ru = strings.languageCode.hasPrefix("ru")
        switch portable {
        case let .savedTagsDeferred(count):
            return ru
                ? "Каталог тегов добавлен, но \(count) связей с сообщениями пока недоступны. Откройте Избранное и повторите импорт исходного архива."
                : "Tags were added, but \(count) message links are not available yet. Open Saved Messages and retry importing the original archive."
        case .pendingClear:
            return ru
                ? "Предыдущая очистка не завершена или её состояние недоступно. Сначала проверьте раздел Данные и резервные копии; архив не должен восстановить удаляемые данные."
                : "A previous clear is incomplete or its state is unavailable. Check Data & Backup first; the archive must not restore data being cleared."
        }
    }
    guard let error = error as? JerkgramArchiveValidationError else { return strings.archiveErrorGeneric }
    switch error {
    case .unavailableAccount: return strings.archiveErrorAccount
    case .settingsConfirmationRequired: return strings.archiveErrorConfirmation
    case .conflictsPresent: return strings.archiveErrorConflicts
    default: return strings.archiveErrorInvalid
    }
}

private let jerkgramPortableBooleanKeys: [String] = [
    "jerkgram.Profile.Enabled", "jerkgram.Profile.ShowIds", "jerkgram.Profile.ShowDCs",
    "jerkgram.Profile.ShowRegistration", "jerkgram.Glass.Enabled", "jerkgram.Settings.Translucency",
    "jerkgram.ProfileBlur.Avatar", "jerkgram.ProfileBlur.Animated",
    "jerkgram.ProfileBlur.Tint", "jerkgram.ProfileBlur.Reduced",
    "jerkgram.GhostMode.Enabled", "jerkgram.GhostMode.ReadMessages", "jerkgram.GhostMode.TypingActions",
    "jerkgram.GhostMode.HideRecording", "jerkgram.GhostMode.HideUploading",
    "jerkgram.GhostMode.HideStickerActivity", "jerkgram.GhostMode.HideGameActivity",
    "jerkgram.GhostMode.HideEmojiActivity", "jerkgram.GhostMode.Presence",
    "jerkgram.GhostMode.ScheduledSend", "jerkgram.Messages.SaveDeleted",
    "jerkgram.Messages.ShowDeleted", "jerkgram.Messages.SaveEditHistory",
    "jerkgram.Messages.ShowEditHistory", "jerkgram.Messages.DeletedPortableReplies",
    "jerkgram.Messages.PreserveDeletedMedia", "jerkgram.Appearance.ShowRamUnderClock",
    "jerkgram.Appearance.MessageSeconds", "jerkgram.Appearance.HideOwnPhone",
    "jerkgram.ProtectedContent.Enabled", "jerkgram.ProtectedContent.GalleryShare",
    "jerkgram.ProtectedContent.GallerySave", "jerkgram.ProtectedContent.GalleryCopy",
    "jerkgram.ProtectedContent.ChatSave", "jerkgram.ProtectedContent.ChatCopy",
    "jerkgram.ProtectedContent.ChatForward", "jerkgram.ProtectedContent.AllowScreenshots",
    "jerkgram.ProtectedContent.AllowScreenRecording",
    "jerkgram.ProtectedContent.OneTimeScreenshots",
    "jerkgram.ProtectedContent.OneTimeScreenRecording",
    "jerkgram.ProtectedContent.OneTimeSave", "jerkgram.Stories.Save",
    "jerkgram.Stars.LocalBalance.Enabled",
    "jerkgram.Gram.LocalBalance.Enabled",
    "jerkgram.Messages.HideBlockedMessages", "jerkgram.Messages.HideBlockedReactions",
    JerkgramSponsoredContentPolicy.preferenceKey, JerkgramDefaultFolderSettings.preferenceKey,
    JerkgramTranslationSettings.preferenceKey, JerkgramLocalPremiumPolicy.savedTagsKey,
]

private let jerkgramPortableStringKeys = [
    "jerkgram.Messages.SendTextStyle",
    "jerkgram.Stars.LocalBalance.Amount",
    "jerkgram.Gram.LocalBalance.Amount",
    "jerkgram.Stars.LocalBalance.BaseAmount",
    JerkgramDownloadBoostSettings.preferenceKey,
]

private let jerkgramPortableIntegerKeys = [
    "jerkgram.Messages.DeletedMediaCacheLimit",
    "jerkgram.Messages.DeletedMediaRetentionDays",
]

private let jerkgramPortableGlobalBooleanKeys = [
    JerkgramLocalPremiumPolicy.preferenceKey, JerkgramAppIconAccess.preferenceKey,
]

private func jerkgramValidatePortableSettings(_ snapshot: JerkgramSettingsSnapshot) throws {
    guard Set(snapshot.toggles.keys).isSubset(of: Set(jerkgramPortableBooleanKeys)),
          Set(snapshot.integerValues.keys).isSubset(of: Set(jerkgramPortableIntegerKeys)),
          Set(snapshot.stringValues.keys).isSubset(of: Set(jerkgramPortableStringKeys)),
          Set(snapshot.globalToggles?.keys.map { $0 } ?? []).isSubset(of: Set(jerkgramPortableGlobalBooleanKeys)),
          snapshot.stringValues[JerkgramDownloadBoostSettings.preferenceKey].map({ JerkgramDownloadBoostMode(rawValue: $0) != nil }) ?? true else {
        throw JerkgramArchiveValidationError.unsafePath("settings-keys")
    }
    if let version = snapshot.ghostSettingsVersion {
        guard version == 1 else { throw JerkgramArchiveValidationError.unsupportedVersion(version) }
    } else if snapshot.ghostExceptions != nil || snapshot.toggles["jerkgram.GhostMode.Enabled"] != nil {
        throw JerkgramArchiveValidationError.unsupportedVersion(0)
    }
    try snapshot.ghostExceptions?.validate()
    if let appearance = snapshot.localAppearance {
        _ = try JerkgramLocalAppearanceBackup.decode(appearance, accountPeerId: snapshot.accountPeerId, testing: false)
    }
    if let tags = snapshot.localSavedTags {
        _ = try LocalSavedTagsPortableSnapshot.decode(tags, peer: snapshot.accountPeerId, testing: false)
    }
    if let localChatFolders = snapshot.localChatFolders {
        _ = try JerkgramLocalChatFolderBackup.decode(localChatFolders)
    }
}

private func jerkgramCoreRootURL() -> URL {
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Jerkgram", isDirectory: true)
}

private func jerkgramSettingsSnapshot(accountPeerId: Int64) throws -> JerkgramSettingsSnapshot {
    var toggles: [String: Bool] = [:]
    var strings: [String: String] = [:]
    var integers: [String: Int64] = [:]
    for key in jerkgramPortableBooleanKeys {
        let scoped = "jerkgram.account.\(accountPeerId).setting.\(key)"
        if let object = UserDefaults.standard.object(forKey: scoped) {
            guard let number = object as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw CocoaError(.fileReadCorruptFile) }
            toggles[key] = number.boolValue
        }
    }
    for key in jerkgramPortableStringKeys {
        let scoped = "jerkgram.account.\(accountPeerId).setting.\(key)"
        if let object = UserDefaults.standard.object(forKey: scoped) {
            guard let value = object as? String else { throw CocoaError(.fileReadCorruptFile) }
            strings[key] = value
        }
    }
    for key in jerkgramPortableIntegerKeys {
        let scoped = "jerkgram.account.\(accountPeerId).setting.\(key)"
        if let object = UserDefaults.standard.object(forKey: scoped) {
            guard let value = object as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value == NSNumber(value: value.int64Value) else { throw CocoaError(.fileReadCorruptFile) }
            integers[key] = value.int64Value
        }
    }
    let exceptionKey = "jerkgram.account.\(accountPeerId).setting.jerkgram.GhostMode.Exceptions"
    var exceptions: JerkgramGhostExceptionsSnapshot?
    if let object = UserDefaults.standard.object(forKey: exceptionKey) {
        guard let peers = object as? [String: Any] else { throw JerkgramArchiveValidationError.unsafePath("ghost-exceptions") }
        var typed: [String: [String: Bool]] = [:]
        for (peer, object) in peers {
            guard let values = object as? [String: Any] else { throw JerkgramArchiveValidationError.unsafePath("ghost-exceptions") }
            typed[peer] = [:]
            for (flag, object) in values {
                guard let number = object as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw JerkgramArchiveValidationError.unsafePath("ghost-exceptions") }
                typed[peer]?[flag] = number.boolValue
            }
        }
        let value = JerkgramGhostExceptionsSnapshot(peers: typed)
        try value.validate()
        exceptions = value
    }
    var globalToggles: [String: Bool] = [:]
    for key in jerkgramPortableGlobalBooleanKeys {
        if let object = UserDefaults.standard.object(forKey: key) {
            guard let value = object as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw CocoaError(.fileReadCorruptFile) }
            globalToggles[key] = value.boolValue
        }
    }
    return JerkgramSettingsSnapshot(
        accountPeerId: accountPeerId,
        toggles: toggles,
        integerValues: integers,
        stringValues: strings,
        ghostExceptions: exceptions,
        ghostSettingsVersion: 1,
        globalToggles: globalToggles
    )
}

/// Internal staging only. The final document-provider copy is intentionally
/// controlled by the user/provider, not by these local attributes.
private let jerkgramArchiveMaintenanceLock = NSLock()
private var jerkgramArchiveMaintenanceLast: Date?

public func jerkgramScheduleArchiveStagingMaintenance() {
    let now = Date()
    jerkgramArchiveMaintenanceLock.lock()
    let due = jerkgramArchiveMaintenanceLast.map { now.timeIntervalSince($0) >= 3600 || now < $0 } ?? true
    if due { jerkgramArchiveMaintenanceLast = now }
    jerkgramArchiveMaintenanceLock.unlock()
    guard due else { return }
    Queue.concurrentDefaultQueue().async {
        _ = try? JerkgramArchiveStaging.sweepOrphans(temporaryRoot: FileManager.default.temporaryDirectory, now: now)
    }
}

func jerkgramArchiveJournalOwner(_ account: Account) -> JerkgramArchiveJournalOwner {
    return JerkgramArchiveJournalOwner(recordId: account.id.int64, peerId: account.peerId.toInt64(), isTesting: account.testingEnvironment)
}

private func jerkgramArchiveJournal() throws -> JerkgramArchiveImportJournal {
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
        throw CocoaError(.fileReadUnknown)
    }
    return JerkgramArchiveImportJournal(root: support.appendingPathComponent("JerkgramArchiveContinuity", isDirectory: true))
}

func jerkgramMultiOwnerClearJournal() throws -> JerkgramMultiOwnerClearJournal {
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
        throw CocoaError(.fileReadUnknown)
    }
    return JerkgramMultiOwnerClearJournal(root: support.appendingPathComponent("JerkgramClearContinuity", isDirectory: true))
}

func jerkgramArchivePendingClearCategories(account: Account) -> Set<String>? {
    do { return try jerkgramMultiOwnerClearJournal().pending(owner: jerkgramArchiveJournalOwner(account)) }
    catch { return nil }
}

// Called only by the storage measurement worker; unreadable metadata is
// conservative evidence that an earlier import may not have completed.
func jerkgramArchiveHasIncompleteImport(account: Account) -> Bool {
    do { return try jerkgramArchiveJournal().pending(owner: jerkgramArchiveJournalOwner(account)) != nil }
    catch { return true }
}

private func jerkgramArchiveRecoveryNotice(account: Account, ru: Bool) -> String {
    guard jerkgramArchiveHasIncompleteImport(account: account) else { return "" }
    return ru ? "\n\nПредыдущий импорт мог быть прерван. Повторите импорт исходного файла для завершения. Очищенные данные не восстанавливаются автоматически." : "\n\nAn earlier import may have been interrupted. Re-select the original file to finish; cleared data is never restored automatically."
}

private func jerkgramArchiveManifestFingerprint(_ data: Data) -> String {
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Called with the per-account archive lease already held, on a worker.
private func jerkgramRequireCompletedClear(_ account: Account) throws {
    guard let pending = jerkgramArchivePendingClearCategories(account: account), pending.isEmpty else {
        throw JerkgramArchivePortableImportError.pendingClear
    }
}

private func jerkgramRequireArchiveAccess(_ account: Account) throws {
    guard account.jerkgramArchiveAccessAllowed() else {
        throw JerkgramArchiveValidationError.unavailableAccount(account.peerId.toInt64())
    }
}

private func jerkgramArchiveProtectedStagingDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    try jerkgramArchiveProtectStaging(url)
}
private func jerkgramArchiveProtectStaging(_ url: URL) throws {
    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
    var owned = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try owned.setResourceValues(values)
}

/// The final retained user media is durable, unlike its staging copy.
private func jerkgramArchiveProtectPersistentMedia(_ url: URL) throws {
    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
    var owned = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = false
    try owned.setResourceValues(values)
}

/// Applies policy to actual extracted/copied bytes, not just the root.
/// The extractor has already bounded the inventory; reject links or unexpected
/// filesystem types rather than treating a partial protection pass as success.
private func jerkgramProtectArchiveTree(_ root: URL) throws {
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
    var enumerationError: Error?
    guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, error in enumerationError = error; return false }) else {
        throw CocoaError(.fileReadUnknown)
    }
    var count = 0
    for case let entry as URL in entries {
        count += 1
        guard count <= 65536 else { throw CocoaError(.fileReadTooLarge) }
        let values = try entry.resourceValues(forKeys: Set(keys))
        guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try jerkgramArchiveProtectStaging(entry)
    }
    if let enumerationError { throw enumerationError }
}

private func jerkgramWritePayload<T: Encodable>(
    _ value: T,
    component: JerkgramArchiveComponent,
    relativePath: String,
    rootURL: URL,
    recordCount: Int
) throws -> JerkgramArchivePayloadDescriptor {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    let url = rootURL.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    try jerkgramArchiveProtectStaging(url)
    return JerkgramArchivePayloadDescriptor(
        component: component,
        relativePath: relativePath,
        recordCount: recordCount,
        uncompressedBytes: Int64(data.count),
        sha256: JerkgramSHA256.hex(data)
    )
}

private func jerkgramPresentArchiveExportError(
    context: AccountContext,
    controller: ViewController,
    text: String
) {
    Queue.mainQueue().async { [weak controller] in
        guard let controller, controller.viewIfLoaded?.window != nil else { return }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let alert = textAlertController(
            context: context,
            title: presentationData.strings.jerkgram.exportArchive,
            text: text,
            actions: [
                TextAlertAction(
                    type: .defaultAction,
                    title: presentationData.strings.Common_OK,
                    action: {}
                )
            ]
        )
        controller.present(alert, in: .window(.root), with: nil)
    }
}

private let jerkgramMaximumPortableArchiveBytes = UInt64(JerkgramArchiveV2.maximumUncompressedBytes) + 16 * 1024 * 1024

private func jerkgramNewArchiveRecoveryCode() -> String {
    return SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
}

private func jerkgramValidArchiveRecoveryCode(_ value: String) -> String? {
    let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = Data(base64Encoded: code), data.count == 32, data.base64EncodedString() == code else { return nil }
    return code
}

private func jerkgramPresentArchiveRecoveryConfirmation(context: AccountContext, controller: ViewController, code: String) {
    let presentation = context.sharedContext.currentPresentationData.with { $0 }
    let ru = presentation.strings.jerkgram.languageCode.hasPrefix("ru")
    let alert = textAlertController(context: context, title: ru ? "Код восстановления архива" : "Archive recovery code",
        text: (ru ? "Сохраните код отдельно от архива. Без него восстановить эту экспортированную копию невозможно. Jerkgram не сохраняет код.\n\n" : "Save this code separately from the archive. This exported copy cannot be recovered without it. Jerkgram does not store the code.\n\n") + code,
        actions: [TextAlertAction(type: .genericAction, title: presentation.strings.Common_Cancel, action: {}),
                  TextAlertAction(type: .defaultAction, title: ru ? "Копировать код" : "Copy code", action: {
                      // Explicit action only; never sync the recovery code to Universal Clipboard.
                      UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                      Queue.mainQueue().async { jerkgramPresentArchiveRecoveryConfirmation(context: context, controller: controller, code: code) }
                  }),
                  TextAlertAction(type: .defaultAction, title: ru ? "Код сохранён, экспорт" : "Saved code, export", action: {
                      jerkgramPresentConfirmedArchiveExport(context: context, controller: controller, recoveryCode: code)
                  })])
    controller.present(alert, in: .window(.root), with: nil)
}

public func jerkgramPresentArchiveExport(context: AccountContext, controller: ViewController) {
    let presentation = context.sharedContext.currentPresentationData.with { $0 }
    let ru = presentation.strings.jerkgram.languageCode.hasPrefix("ru")
    let alert = textAlertController(context: context, title: presentation.strings.jerkgram.exportArchive,
        text: ru ? "Рекомендуется зашифрованная копия с отдельным кодом восстановления. Совместимый архив без шифрования может содержать личную историю и медиа. Очистка внутри приложения не удаляет экспортированные копии." : "An encrypted copy with a separate recovery code is recommended. A compatible unencrypted archive may contain private history and media. Clearing in the app does not remove exported copies.",
        actions: [TextAlertAction(type: .genericAction, title: presentation.strings.Common_Cancel, action: {}),
                  TextAlertAction(type: .defaultAction, title: ru ? "Зашифрованный архив" : "Encrypted archive", action: {
                      jerkgramPresentArchiveRecoveryConfirmation(context: context, controller: controller, code: jerkgramNewArchiveRecoveryCode())
                  }),
                  TextAlertAction(type: .defaultAction, title: ru ? "Без шифрования" : "Unencrypted", action: {
                      jerkgramPresentConfirmedArchiveExport(context: context, controller: controller, recoveryCode: nil)
                  })])
    controller.present(alert, in: .window(.root), with: nil)
}

private func jerkgramPresentConfirmedArchiveExport(context: AccountContext, controller: ViewController, recoveryCode: String?) {
    let accountPeerId = context.account.peerId.toInt64()
    let operationURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("jerkgram-export-\(UUID().uuidString)", isDirectory: true)
    let workURL = operationURL.appendingPathComponent("payload", isDirectory: true)
    guard let operation = JerkgramArchiveOperation(accountPeerId: accountPeerId, directory: operationURL) else {
        let ru = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.languageCode.hasPrefix("ru") }
        jerkgramPresentArchiveExportError(context: context, controller: controller,
            text: ru ? "Не удалось начать экспорт. Дождитесь окончания других операций с данными и повторите попытку." : "Could not start the export. Wait for other data operations to finish and try again.")
        return
    }

    // Full event snapshotting, JSON encoding and ZIP creation are intentionally
    // kept off the UI thread. Flush the recorder on this worker first so the
    // archive does not race the 250 ms capture buffer and silently miss the
    // newest deleted/edited events.
    Queue.concurrentDefaultQueue().async { [weak controller] in
        let outputURL = operationURL.appendingPathComponent("Jerkgram-Archive.jerkgram")
        do {
            try jerkgramRequireArchiveAccess(context.account)
            try jerkgramRequireCompletedClear(context.account)
            try JerkgramCaptureRecorder.flushSynchronously(accountPeerId: accountPeerId)
            try jerkgramRequireArchiveAccess(context.account)
            try jerkgramArchiveProtectedStagingDirectory(operationURL)
            try jerkgramArchiveProtectedStagingDirectory(workURL)
            let base = "accounts/\(accountPeerId)"
            var settings = try jerkgramSettingsSnapshot(accountPeerId: accountPeerId)
            // This newly created snapshot explicitly records an empty
            // exception list; absent components in older archives still merge.
            if settings.ghostExceptions == nil { settings.ghostExceptions = JerkgramGhostExceptionsSnapshot(peers: [:]) }
            let folderAdmission = JerkgramArchiveFolderAdmission()
            guard let folders = try jerkgramWaitForFolderTransaction(admission: folderAdmission,
                signal: context.engine.peers.localChatFolderBackup(admission: folderAdmission)) else {
                throw JerkgramArchiveValidationError.unavailableAccount(accountPeerId)
            }
            settings.localChatFolders = try JSONEncoder().encode(folders)
            let appearance = try jerkgramAwaitAppearanceBackup(account: context.account)
            switch appearance {
            case .missing: break
            case let .value(value): settings.localAppearance = try JSONEncoder().encode(value)
            case .unavailable: throw JerkgramArchiveValidationError.unavailableAccount(accountPeerId)
            }
            let tagAdmission = JerkgramArchiveFolderAdmission()
            settings.localSavedTags = try jerkgramWaitForFolderTransaction(admission: tagAdmission,
                signal: context.account.exportJerkgramLocalSavedTags(admission: tagAdmission)).get()
            try jerkgramValidatePortableSettings(settings)
            let retention = JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
            let eventStore = JerkgramJSONLEventStore(rootURL: jerkgramCoreRootURL())

            // Never convert a canonical-store failure into an apparently valid
            // empty archive. If reading history fails, surface that failure and
            // leave the user's canonical store untouched.
            _ = try jerkgramArchiveOwnedPath(root: jerkgramCoreRootURL(), relative: "accounts/\(accountPeerId)/events.jsonl")
            let canonical = try eventStore.archiveEventsForExport(accountPeerId: accountPeerId, maximumPlaintextBytes: 64 * 1024 * 1024)
            let portable = try JerkgramNativeHistoryPortableMerge(accountPeerId: accountPeerId, canonical: canonical)
            var cursor: MessageIndex?
            repeat {
                try jerkgramRequireArchiveAccess(context.account)
                let admission = JerkgramArchiveFolderAdmission()
                guard let page = try jerkgramWaitForFolderTransaction(admission: admission,
                    signal: jerkgramPortableNativeHistoryPage(account: context.account, after: cursor, admission: admission)) else {
                    throw JerkgramArchiveValidationError.unavailableAccount(accountPeerId)
                }
                for row in page.rows { try portable.include(row) }
                guard cursor == nil || page.next == nil || cursor != page.next else { throw CocoaError(.fileReadCorruptFile) }
                cursor = page.next
                // The scan is explicitly invoked on the export worker only;
                // each short native transaction releases Postbox between pages.
                if cursor != nil { Thread.sleep(forTimeInterval: 0.005) }
            } while cursor != nil
            let events = portable.events
            let descriptors = try [
                jerkgramWritePayload(
                    settings,
                    component: .settingsSnapshot,
                    relativePath: "\(base)/settings.json",
                    rootURL: workURL,
                    recordCount: settings.toggles.count + settings.stringValues.count + settings.integerValues.count + (settings.globalToggles?.count ?? 0)
                ),
                jerkgramWritePayload(
                    retention,
                    component: .retentionPolicies,
                    relativePath: "\(base)/retention.json",
                    rootURL: workURL,
                    recordCount: retention.chatOverrides.count + 1
                ),
                jerkgramWritePayload(
                    events,
                    component: .canonicalEvents,
                    relativePath: "\(base)/events.json",
                    rootURL: workURL,
                    recordCount: events.count
                ),
            ]
            let manifest = JerkgramArchiveManifestV2(
                createdAtMs: Int64(Date().timeIntervalSince1970 * 1000.0),
                accounts: [
                    JerkgramArchiveAccountManifest(
                        accountPeerId: accountPeerId,
                        payloads: descriptors
                    )
                ]
            )
            try jerkgramExpandedExportManifest(context: context, root: workURL, manifest: manifest).write(
                to: workURL.appendingPathComponent("manifest.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            try jerkgramProtectArchiveTree(workURL)
            let inner = recoveryCode == nil ? outputURL : operationURL.appendingPathComponent("inner.zip")
            guard SSZipArchive.createZipFile(atPath: inner.path, withContentsOfDirectory: workURL.path) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try jerkgramArchiveProtectStaging(inner)
            if let recoveryCode {
                let result = inner.path.withCString { source in
                    outputURL.path.withCString { destination in
                        recoveryCode.withCString { JerkgramCreateProtectedArchive(source, destination, $0, jerkgramMaximumPortableArchiveBytes) }
                    }
                }
                guard result == 0 else { throw CocoaError(.fileWriteUnknown) }
                try jerkgramArchiveProtectStaging(outputURL)
                try FileManager.default.removeItem(at: inner)
            }
            // Keep only the provider handoff copy, not its plaintext staging tree.
            try FileManager.default.removeItem(at: workURL)

            Queue.mainQueue().async { [weak controller] in
                guard let controller, controller.viewIfLoaded?.window != nil else {
                    operation.finish()
                    return
                }
                guard context.account.jerkgramArchiveAccessAllowed() else {
                    operation.finish()
                    jerkgramPresentArchiveExportError(context: context, controller: controller,
                        text: context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.archiveErrorAccount })
                    return
                }
                let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                if !presentNativeFileExport(from: controller, url: outputURL,
                    forceDarkTheme: presentationData.theme.overallDarkAppearance,
                    releaseSource: { operation.finish() }) {
                    operation.finish()
                    jerkgramPresentArchiveExportError(context: context, controller: controller,
                        text: presentationData.strings.jerkgram.archiveErrorGeneric)
                }
            }
        } catch {
            operation.finish()
            try? FileManager.default.removeItem(at: outputURL)
            if let controller {
                jerkgramPresentArchiveExportError(
                    context: context,
                    controller: controller,
                    text: jerkgramLocalizedArchiveError(error, context: context)
                )
            }
        }
    }
}

private final class JerkgramRuntimeRetentionStore: JerkgramRetentionConfigurationStore {
    func configuration(accountPeerId: Int64) throws -> JerkgramRetentionConfiguration {
        return JerkgramRetentionRuntime.configuration(accountPeerId: accountPeerId)
    }

    func replace(_ configuration: JerkgramRetentionConfiguration) throws {
        try JerkgramRetentionRuntime.save(configuration)
    }
}

private final class JerkgramUserDefaultsSnapshotStore: JerkgramSettingsSnapshotStore {
    func snapshot(accountPeerId: Int64) throws -> JerkgramSettingsSnapshot {
        var value = try jerkgramSettingsSnapshot(accountPeerId: accountPeerId)
        value.globalToggles = nil
        return value
    }

    func merge(_ incoming: JerkgramSettingsSnapshot) throws {
        try jerkgramValidatePortableSettings(incoming)
        let defaults = UserDefaults.standard
        var values: [String: Any] = [:]
        incoming.toggles.forEach { values[$0.key] = $0.value }
        incoming.stringValues.forEach { values[$0.key] = $0.value }
        incoming.integerValues.forEach { values[$0.key] = $0.value }
        if let exceptions = incoming.ghostExceptions { values["jerkgram.GhostMode.Exceptions"] = exceptions.peers }
        for (key, value) in values {
            let scoped = "jerkgram.account.\(incoming.accountPeerId).setting.\(key)"
            if JerkgramSettingsProjection.writeIfChanged(value, defaults: defaults, key: scoped) {
                JerkgramWave1Instrumentation.add("projectionWrites")
            }
        }
    }

    func replace(_ snapshot: JerkgramSettingsSnapshot) throws {
        // Exact replacement preserves absence for rollback, without rewriting
        // equal values or removing keys immediately before setting them again.
        try jerkgramValidatePortableSettings(snapshot)
        let defaults = UserDefaults.standard
        var values: [String: Any] = [:]
        snapshot.toggles.forEach { values[$0.key] = $0.value }
        snapshot.stringValues.forEach { values[$0.key] = $0.value }
        snapshot.integerValues.forEach { values[$0.key] = $0.value }
        if let exceptions = snapshot.ghostExceptions { values["jerkgram.GhostMode.Exceptions"] = exceptions.peers }
        for key in jerkgramPortableBooleanKeys + jerkgramPortableStringKeys + jerkgramPortableIntegerKeys + ["jerkgram.GhostMode.Exceptions"] {
            if snapshot.ghostSettingsVersion == nil && (key == "jerkgram.GhostMode.Enabled" || key == "jerkgram.GhostMode.Exceptions") { continue }
            let scoped = "jerkgram.account.\(snapshot.accountPeerId).setting.\(key)"
            if values[key] == nil, defaults.object(forKey: scoped) != nil {
                defaults.removeObject(forKey: scoped)
                JerkgramWave1Instrumentation.add("projectionWrites")
            }
        }
        for (key, value) in values {
            let scoped = "jerkgram.account.\(snapshot.accountPeerId).setting.\(key)"
            if JerkgramSettingsProjection.writeIfChanged(value, defaults: defaults, key: scoped) {
                JerkgramWave1Instrumentation.add("projectionWrites")
            }
        }
    }
}

private func jerkgramProjectImportedSettingsToActiveDefaults(_ snapshot: JerkgramSettingsSnapshot) {
    let active = UserDefaults.standard.object(forKey: "jerkgram.Settings.ActiveProjectionAccount.V176") as? NSNumber
    guard active?.int64Value == snapshot.accountPeerId else { return }
    jerkgramActivateAccountSettings(accountPeerId: snapshot.accountPeerId)
    // Archive v2 originally used Jerkgram-prefixed portable names while a few
    // Project both spellings for the three synchronous side-effect settings.
    let legacyRuntimeKeys: [String: String] = [
        "jerkgram.GhostMode.ScheduledSend": "GhostBase.GhostMode.ScheduledSend",
        "jerkgram.ProtectedContent.Enabled": "GhostBase.ProtectedContent.Enabled",
        "jerkgram.ProtectedContent.OneTimeSave": "GhostBase.ProtectedContent.OneTimeSave",
    ]
    let defaults = UserDefaults.standard
    // Preserve the full archive catalog, including portable values outside the
    // Settings page's 49-key snapshot (retention limits and future archive keys).
    var values: [String: Any] = [:]
    snapshot.toggles.forEach { values[$0.key] = $0.value }
    snapshot.stringValues.forEach { values[$0.key] = $0.value }
    snapshot.integerValues.forEach { values[$0.key] = $0.value }
    for (key, value) in values where !key.hasPrefix("jerkgram.GhostMode.") {
        if JerkgramSettingsProjection.writeIfChanged(value, defaults: defaults, key: key) {
            JerkgramWave1Instrumentation.add("projectionWrites")
        }
    }
    for (portableKey, legacyKey) in legacyRuntimeKeys where !portableKey.hasPrefix("jerkgram.GhostMode.") {
        if let value = snapshot.toggles[portableKey] {
            if defaults.object(forKey: legacyKey) as? Bool != value {
                defaults.set(value, forKey: legacyKey)
                JerkgramWave1Instrumentation.add("projectionWrites")
            }
            if legacyKey == "GhostBase.GhostMode.ScheduledSend" {
                let shared = UserDefaults(suiteName: "group.com.jerkgram.ios") ?? defaults
                if shared.object(forKey: legacyKey) as? Bool != value {
                    shared.set(value, forKey: legacyKey)
                    JerkgramWave1Instrumentation.add("projectionWrites")
                }
            }
        }
    }
}

private func jerkgramPresentArchiveImportError(
    context: AccountContext,
    controller: ViewController,
    presentationData: PresentationData,
    text: String
) {
    Queue.mainQueue().async {
        let alert = textAlertController(
            context: context,
            title: presentationData.strings.jerkgram.importArchive,
            text: text,
            actions: [
                TextAlertAction(
                    type: .defaultAction,
                    title: presentationData.strings.Common_OK,
                    action: {}
                )
            ]
        )
        controller.present(alert, in: .window(.root), with: nil)
    }
}

// UI ownership only: the archive validation/merge/rollback paths below stay
// unchanged. Prevent duplicate Files presentations from rapid row taps.
private var jerkgramArchiveImportPickerOwners = Set<ObjectIdentifier>()

private func jerkgramArchiveImportFilePicker(
    presentationData: PresentationData,
    controller: ViewController,
    completion: @escaping ([URL]) -> Void
) -> ViewController? {
    assert(Queue.mainQueue().isCurrent())
    let owner = ObjectIdentifier(controller)
    guard jerkgramArchiveImportPickerOwners.insert(owner).inserted else { return nil }
    let picker = legacyICloudFilePicker(
        theme: presentationData.theme,
        mode: .import,
        documentTypes: ["public.zip-archive", "public.data"],
        completionAfterDismissal: true,
        dismissed: {
            // Release this presentation once, even if its real delegate arrives
            // later. A late old result must not unlock a newly opened picker.
            jerkgramArchiveImportPickerOwners.remove(owner)
        },
        completion: completion
    )
    // The native Files wrapper draws nothing; it is not a Settings surface.
    picker.jerkgramSettingsScope = false
    return picker
}

private func jerkgramRequestArchiveRecoveryCode(context: AccountContext, controller: ViewController,
                                                  completion: @escaping (String?) -> Void) {
    let ru = context.sharedContext.currentPresentationData.with { $0 }.strings.jerkgram.languageCode.hasPrefix("ru")
    let prompt = UIAlertController(title: ru ? "Код восстановления" : "Recovery code",
        message: ru ? "Введите сохранённый код этого архива." : "Enter the saved code for this archive.", preferredStyle: .alert)
    prompt.addTextField { field in
        field.isSecureTextEntry = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
    }
    prompt.addAction(UIAlertAction(title: ru ? "Отмена" : "Cancel", style: .cancel) { _ in completion(nil) })
    prompt.addAction(UIAlertAction(title: ru ? "Открыть" : "Open", style: .default) { [weak prompt] _ in
        completion(prompt?.textFields?.first?.text)
    })
    controller.present(prompt, animated: true)
}

/// Snapshot the selected provider document once. No provider path or mutable
/// file is retained across the recovery-code prompt and later confirmation.
private func jerkgramStageSelectedArchive(_ source: URL, operation: JerkgramArchiveOperation) throws -> URL {
    let accessed = source.startAccessingSecurityScopedResource()
    defer { if accessed { source.stopAccessingSecurityScopedResource() } }
    try jerkgramArchiveProtectedStagingDirectory(operation.directory)
    let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
    let owned = operation.directory.appendingPathComponent("selected-archive")
    guard FileManager.default.createFile(atPath: owned.path, contents: nil,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw CocoaError(.fileWriteUnknown) }
    try jerkgramArchiveProtectStaging(owned)
    let reader = try FileHandle(forReadingFrom: source)
    defer { try? reader.close() }
    let writer = try FileHandle(forWritingTo: owned)
    defer { try? writer.close() }
    var total: UInt64 = 0
    let limit = jerkgramMaximumPortableArchiveBytes + 32 * 1024 * 1024
    while let chunk = try reader.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        guard UInt64(chunk.count) <= limit - total else { throw CocoaError(.fileReadTooLarge) }
        total += UInt64(chunk.count)
        try writer.write(contentsOf: chunk)
    }
    guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
    try writer.synchronize()
    return owned
}

public func jerkgramPresentArchiveImport(context: AccountContext, controller: ViewController) {
    let presentationData = context.sharedContext.currentPresentationData.with { $0 }
    guard let picker = jerkgramArchiveImportFilePicker(presentationData: presentationData, controller: controller, completion: { urls in
        guard let sourceURL = urls.first else { return }
        let operationURL = FileManager.default.temporaryDirectory.appendingPathComponent("jerkgram-import-\(UUID().uuidString)", isDirectory: true)
        guard let operation = JerkgramArchiveOperation(accountPeerId: context.account.peerId.toInt64(), directory: operationURL) else { return }
        Queue.concurrentDefaultQueue().async {
            let staged: URL
            do {
                try jerkgramRequireArchiveAccess(context.account)
                try jerkgramRequireCompletedClear(context.account)
                staged = try jerkgramStageSelectedArchive(sourceURL, operation: operation)
            } catch {
                operation.finish()
                jerkgramPresentArchiveImportError(context: context, controller: controller, presentationData: presentationData,
                    text: jerkgramLocalizedArchiveError(error, context: context))
                return
            }
            let kind = staged.path.withCString { JerkgramInspectProtectedArchive($0, jerkgramMaximumPortableArchiveBytes) }
            if kind == 0 {
                jerkgramProcessArchiveImport(context: context, controller: controller, presentationData: presentationData, sourceURL: staged, operation: operation, recoveryCode: nil)
            } else if kind == 1 {
                Queue.mainQueue().async {
                    jerkgramRequestArchiveRecoveryCode(context: context, controller: controller) { entered in
                        guard let entered else { operation.finish(); return }
                        guard let code = jerkgramValidArchiveRecoveryCode(entered) else {
                            operation.finish()
                            jerkgramPresentArchiveImportError(context: context, controller: controller, presentationData: presentationData,
                                text: presentationData.strings.jerkgram.languageCode.hasPrefix("ru") ? "Неверный формат кода восстановления." : "Invalid recovery code format.")
                            return
                        }
                        Queue.concurrentDefaultQueue().async {
                            jerkgramProcessArchiveImport(context: context, controller: controller, presentationData: presentationData, sourceURL: staged, operation: operation, recoveryCode: code)
                        }
                    }
                }
            } else {
                operation.finish()
                jerkgramPresentArchiveImportError(context: context, controller: controller, presentationData: presentationData,
                    text: jerkgramLocalizedArchiveError(CocoaError(.fileReadCorruptFile), context: context))
            }
        }
    }) else { return }
    controller.present(picker, in: .window(.root), with: nil)
}

/// Worker only. Validation precedes the existing explicit account import confirmation.
private func jerkgramProcessArchiveImport(context: AccountContext, controller: ViewController, presentationData: PresentationData,
                                           sourceURL: URL, operation: JerkgramArchiveOperation, recoveryCode: String?) {
    let operationURL = operation.directory
    let workURL = operationURL.appendingPathComponent("payload", isDirectory: true)
    var handedOff = false
    defer { if !handedOff { operation.finish() } }
    do {
        try jerkgramRequireArchiveAccess(context.account)
        try jerkgramArchiveProtectedStagingDirectory(operationURL)
        let archiveURL: URL
        if let recoveryCode {
            let inner = operation.directory.appendingPathComponent("inner.zip")
            let opened = sourceURL.path.withCString { archive in
                inner.path.withCString { destination in
                    recoveryCode.withCString { JerkgramOpenProtectedArchive(archive, destination, $0, jerkgramMaximumPortableArchiveBytes) }
                }
            }
            guard opened == 0 else { throw CocoaError(.fileReadCorruptFile) }
            try jerkgramArchiveProtectStaging(inner)
            archiveURL = inner
        } else { archiveURL = sourceURL }
        let extracted = archiveURL.path.withCString { archive in
            workURL.path.withCString { destination in
                JerkgramExtractBoundedZip(archive, destination, UInt64(JerkgramArchiveV2.maximumUncompressedBytes), 65536)
            }
        }
        guard extracted == 0 else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.removeItem(at: archiveURL)
        if recoveryCode != nil { try FileManager.default.removeItem(at: sourceURL) }
        try jerkgramArchiveProtectStaging(workURL)
        try jerkgramProtectArchiveTree(workURL)
        let manifestURL = workURL.appendingPathComponent("manifest.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: manifestURL.path)
        guard let bytes = (attributes[.size] as? NSNumber)?.int64Value, bytes > 0, bytes <= 4 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let manifestData = try Data(contentsOf: manifestURL)
        let header = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        if (header?["schemaVersion"] as? NSNumber)?.intValue == 3 {
            try jerkgramImportExpandedArchive(context: context, controller: controller, presentationData: presentationData, root: workURL, data: manifestData, operation: operation)
            handedOff = true
            return
        }
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(
            JerkgramArchiveManifestV2.self,
            from: manifestData
        )
        try JerkgramArchiveV2.validateManifestVersion(manifest)
        let accountPeerId = context.account.peerId.toInt64()
        guard let account = manifest.accounts.first(where: { $0.accountPeerId == accountPeerId }) else {
            throw JerkgramArchiveValidationError.unavailableAccount(accountPeerId)
        }

        var payloads: [String: Data] = [:]
        for descriptor in account.payloads {
            guard descriptor.uncompressedBytes >= 0, descriptor.uncompressedBytes <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            try JerkgramArchiveV2.validateRelativePath(descriptor.relativePath)
            let payloadURL = workURL.appendingPathComponent(descriptor.relativePath)
            let attributes = try FileManager.default.attributesOfItem(atPath: payloadURL.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == descriptor.uncompressedBytes else { throw CocoaError(.fileReadCorruptFile) }
            payloads[descriptor.relativePath] = try Data(contentsOf: payloadURL)
        }
        try JerkgramArchiveV2.validateExtractedPayloads(
            manifest: JerkgramArchiveManifestV2(
                createdAtMs: manifest.createdAtMs,
                accounts: [account]
            ),
            payloads: payloads
        )

        let base = "accounts/\(accountPeerId)"
        guard let settingsData = payloads["\(base)/settings.json"],
              let retentionData = payloads["\(base)/retention.json"],
              let eventsData = payloads["\(base)/events.json"] else {
            throw JerkgramArchiveValidationError.missingPayload(base)
        }
        let settings = try decoder.decode(JerkgramSettingsSnapshot.self, from: settingsData)
        try jerkgramValidatePortableSettings(settings)
        let retention = try decoder.decode(JerkgramRetentionConfiguration.self, from: retentionData)
        let events = try decoder.decode([JerkgramCanonicalEvent].self, from: eventsData)
        try jerkgramValidatePortableMediaEvents(events, accountPeerId: accountPeerId)
        try JerkgramArchiveV2.validateAccountPayloads(
            accountPeerId: accountPeerId,
            settings: settings,
            retention: retention,
            events: events
        )

        let recoveryNotice = jerkgramArchiveRecoveryNotice(account: context.account, ru: presentationData.strings.jerkgram.languageCode.hasPrefix("ru"))
        let fingerprint = jerkgramArchiveManifestFingerprint(manifestData)
        handedOff = true
        Queue.mainQueue().async {
            let strings = presentationData.strings.jerkgram
            let alert = textAlertController(
                context: context,
                title: strings.importArchive,
                text: strings.importSettingsConfirmation(accountPeerId) + recoveryNotice + jerkgramLegacyArchiveEnvironmentNotice(ru: strings.languageCode.hasPrefix("ru")) + jerkgramArchiveGlobalSettingsNotice(settings, ru: strings.languageCode.hasPrefix("ru")),
                actions: [
                    TextAlertAction(
                        type: .genericAction,
                        title: presentationData.strings.Common_Cancel,
                        action: { operation.finish() }
                    ),
                    TextAlertAction(
                        type: .defaultAction,
                        title: strings.importSettings,
                        action: {
                            // ArchiveTransaction loads/merges and may atomically
                            // rewrite the complete canonical account store. Keep
                            // that transaction and its rollback away from UI.
                            Queue.concurrentDefaultQueue().async {
                                defer { operation.finish() }
                                do {
                                    try jerkgramRequireArchiveAccess(context.account)
                                    try JerkgramCaptureRecorder.flushSynchronously(accountPeerId: accountPeerId)
                                    try jerkgramRequireArchiveAccess(context.account)
                                    try jerkgramPreflightImportedLocalAppearance(settings, account: context.account)
                                    let journal = try jerkgramArchiveJournal()
                                    var intent = try journal.beginConfirmed(owner: jerkgramArchiveJournalOwner(context.account), manifestSHA256: fingerprint)
                                    let eventStore = JerkgramJSONLEventStore(
                                        rootURL: jerkgramCoreRootURL()
                                    )
                                    let settingsStore = JerkgramUserDefaultsSnapshotStore()
                                    var scopedSettings = settings
                                    scopedSettings.globalToggles = nil
                                    try JerkgramArchiveTransaction.apply(
                                        selectedAccountPeerIds: [accountPeerId],
                                        availableAccountPeerIds: [context.account.peerId.toInt64()],
                                        incomingEvents: [accountPeerId: events],
                                        incomingSettings: [accountPeerId: scopedSettings],
                                        confirmSettingsChanges: true,
                                        eventStore: eventStore,
                                        settingsStore: settingsStore,
                                        incomingRetention: [accountPeerId: retention],
                                        retentionStore: JerkgramRuntimeRetentionStore()
                                    )
                                    intent = try journal.advance(intent, to: .storesApplied)
                                    try jerkgramRequireArchiveAccess(context.account)
                                    try jerkgramRestoreImportedLocalFolders(settings, context: context)
                                    try jerkgramRestoreImportedLocalAppearance(settings, account: context.account)
                                    try jerkgramCompleteArchiveImportPresentation(settings, context: context)
                                    try jerkgramRestoreImportedSavedTags(settings, account: context.account)
                                    intent = try journal.advance(intent, to: .foldersApplied)
                                    try journal.finish(intent)
                                } catch {
                                    jerkgramPresentArchiveImportError(
                                        context: context,
                                        controller: controller,
                                        presentationData: presentationData,
                                        text: jerkgramLocalizedArchiveError(error, context: context) + jerkgramArchiveRecoveryNotice(account: context.account, ru: presentationData.strings.jerkgram.languageCode.hasPrefix("ru"))
                                    )
                                }
                            }
                        }
                    ),
                ]
            )
            controller.present(alert, in: .window(.root), with: nil)
        }
    } catch {
        jerkgramPresentArchiveImportError(
            context: context,
            controller: controller,
            presentationData: presentationData,
            text: jerkgramLocalizedArchiveError(error, context: context)
        )
    }
}

// Both picker callbacks and picker destruction release the single export slot.
// This lease owns only a URL; it cannot retain a controller, Account or picker.
private final class JerkgramBotBridgeDiagnosticExportLease {
    let url: URL
    init(_ url: URL) { self.url = url }
    func release() { jerkgramReleaseBotBridgeDiagnosticExport(self.url) }
    deinit { jerkgramReleaseBotBridgeDiagnosticExport(self.url) }
}

// Dedicated BOTBRIDGE1 redacted JSON only. The facade owns all I/O and export lifetime.
public func jerkgramPresentBotBridgeDiagnosticExport(context: AccountContext, controller: ViewController) {
    jerkgramExportBotBridgeDiagnostics { [weak controller] result in
        Queue.mainQueue().async { [weak controller] in
            guard let controller = controller else {
                if case let .success(url) = result { jerkgramReleaseBotBridgeDiagnosticExport(url) }
                return
            }
            switch result {
            case let .success(url):
                let lease = JerkgramBotBridgeDiagnosticExportLease(url)
                let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                if !presentNativeFileExport(from: controller, url: url,
                    forceDarkTheme: presentationData.theme.overallDarkAppearance,
                    releaseSource: { lease.release() }) {
                    lease.release()
                    jerkgramPresentArchiveExportError(context: context, controller: controller,
                        text: presentationData.strings.jerkgram.archiveErrorGeneric)
                }
            case let .failure(error):
                let isRussian = context.sharedContext.currentPresentationData.with { $0.strings.jerkgram.languageCode == "ru" }
                let text: String
                switch error {
                case .busy: text = isRussian ? "Экспорт уже открыт." : "An export is already open."
                case .storage: text = isRussian ? "Не удалось подготовить диагностику." : "Could not prepare diagnostics."
                }
                controller.present(textAlertController(context: context, title: "BOTBRIDGE1", text: text, actions: [TextAlertAction(type: .defaultAction, title: "OK", action: {})]), in: .window(.root))
            }
        }
    }
}

// MARK: Expanded archive v3, additive and retryable across process death
// Successful portions never replace old history. A failed attempt can leave
// newly imported history/media; retry verifies immutable identities and resumes.
// No startup blocking, capture hooks or background polling are introduced.
private struct JerkgramArchiveFileDescriptor: Codable {
    let relativePath: String
    let byteCount: Int64
    let sha256: String
    let modifiedAt: Double?
}

private struct JerkgramExpandedArchiveManifest: Codable {
    let schemaVersion: Int
    let accountPeerId: Int64
    let environment: String?
    let createdAtMs: Int64
    let account: JerkgramArchiveAccountManifest
    let observer: JerkgramProfileHistoryArchiveInventory
    let files: [JerkgramArchiveFileDescriptor]
}

private final class JerkgramArchiveOperation {
    let accountPeerId: Int64
    let lease: UUID
    let directory: URL
    private let lock = NSLock()
    private var finished = false

    init?(accountPeerId: Int64, directory: URL) {
        guard let lease = JerkgramLocalStorageOperations.begin(accountPeerId: accountPeerId) else { return nil }
        guard JerkgramArchiveStaging.register(directory, temporaryRoot: FileManager.default.temporaryDirectory) else {
            JerkgramLocalStorageOperations.end(accountPeerId: accountPeerId, lease: lease)
            return nil
        }
        self.accountPeerId = accountPeerId
        self.lease = lease
        self.directory = directory
    }

    func finish() {
        self.lock.lock()
        let shouldFinish = !self.finished
        self.finished = true
        self.lock.unlock()
        guard shouldFinish else { return }
        let directory = self.directory, account = self.accountPeerId, lease = self.lease
        Queue.concurrentDefaultQueue().async {
            try? FileManager.default.removeItem(at: directory)
            JerkgramArchiveStaging.release(directory)
            JerkgramLocalStorageOperations.end(accountPeerId: account, lease: lease)
        }
    }
    deinit { self.finish() }
}

private func jerkgramArchiveFileDigest(_ url: URL) throws -> (Int64, String) {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
          ((attributes[.referenceCount] as? NSNumber)?.intValue ?? 1) == 1 else { throw CocoaError(.fileReadCorruptFile) }
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    var digest = CryptoKit.SHA256()
    var count: Int64 = 0
    while true {
        let data = try input.read(upToCount: 1024 * 1024) ?? Data()
        if data.isEmpty { break }
        guard Int64(data.count) <= JerkgramArchiveV2.maximumUncompressedBytes - count else { throw CocoaError(.fileReadTooLarge) }
        count += Int64(data.count)
        digest.update(data: data)
    }
    return (count, digest.finalize().map { String(format: "%02x", $0) }.joined())
}

private func jerkgramArchiveOwnedPath(root: URL, relative: String) throws -> URL {
    try JerkgramArchiveV2.validateRelativePath(relative)
    let manager = FileManager.default
    var current = root
    if manager.fileExists(atPath: current.path), (try current.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw CocoaError(.fileReadCorruptFile) }
    for component in relative.split(separator: "/") {
        current.appendPathComponent(String(component))
        if manager.fileExists(atPath: current.path), (try current.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw CocoaError(.fileReadCorruptFile) }
    }
    return current
}

private func jerkgramArchiveCanonicalMediaPath(_ path: String, accountPeerId: Int64) throws {
    try JerkgramArchiveV2.validateRelativePath(path)
    let base = "accounts/\(accountPeerId)/"
    guard path.hasPrefix(base + "media/") || path.hasPrefix(base + "recovered-media/") else {
        // A media reference must never target events/index/settings or keys.
        throw CocoaError(.fileReadCorruptFile)
    }
}

private func jerkgramArchiveAttributesIfExists(_ url: URL) throws -> [FileAttributeKey: Any]? {
    do { return try FileManager.default.attributesOfItem(atPath: url.path) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
}

private func jerkgramValidatePortableMediaEvents(_ events: [JerkgramCanonicalEvent], accountPeerId: Int64) throws {
    for event in events where event.payload.metadata["portableNativeMedia"] != nil {
        let reference = try JerkgramNativeRetainedMediaReference.from(event: event, accountPeerId: accountPeerId)
        guard reference.namespace == Namespaces.Message.Cloud,
              PeerId(reference.chatPeerId).namespace != Namespaces.Peer.SecretChat else { throw CocoaError(.fileReadCorruptFile) }
    }
}

private func jerkgramArchiveMediaPath(_ path: String) throws {
    try JerkgramArchiveV2.validateRelativePath(path)
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[1].hasPrefix(".") else { throw CocoaError(.fileReadCorruptFile) }
    let folder = parts[0].split(separator: "_", omittingEmptySubsequences: false)
    guard folder.count == 3, Int64(folder[0]) != nil, Int32(folder[1]) != nil, Int32(folder[2]) != nil else { throw CocoaError(.fileReadCorruptFile) }
}

// This bridge is used only from the user-triggered archive worker, never main
// or the Observer session queue. There is at most one operation per account.
private final class JerkgramArchiveWaitState<T> {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<T, Error>?

    func complete(_ result: Result<T, Error>) {
        lock.lock()
        guard value == nil else { lock.unlock(); return }
        value = result
        lock.unlock()
        semaphore.signal()
    }

    func result() throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return try value.get()
    }
}

private func jerkgramArchiveWait<T>(_ action: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
    let state = JerkgramArchiveWaitState<T>()
    action { state.complete($0) }
    state.semaphore.wait()
    return try state.result()
}

private func jerkgramWaitForFolderTransaction<T>(admission: JerkgramArchiveFolderAdmission, signal: Signal<T, NoError>) throws -> T {
    let state = JerkgramArchiveWaitState<T>()
    let disposable = signal.startStandalone(next: { state.complete(.success($0)) },
        completed: { state.complete(.failure(CocoaError(.fileReadUnknown))) })
    defer { disposable.dispose() }
    if state.semaphore.wait(timeout: .now() + 30) == .timedOut {
        if admission.cancelBeforeExecution() { throw CocoaError(.fileReadUnknown) }
        // An admitted transaction owns its mutation. Do not release its lease
        // or allow a clear to overtake it before its completion.
        state.semaphore.wait()
    }
    return try state.result()
}

private func jerkgramLegacyArchiveEnvironmentNotice(ru: Bool) -> String {
    return ru ? "\n\nСтарый формат не записывает окружение аккаунта. Продолжайте только если архив создан этим аккаунтом в обычной (не тестовой) сети." : "\n\nThis older format does not record the account environment. Continue only if this archive came from this account on the production (not test) network."
}

private func jerkgramArchiveGlobalSettingsNotice(_ settings: JerkgramSettingsSnapshot, ru: Bool) -> String {
    guard !(settings.globalToggles?.isEmpty ?? true) else { return "" }
    return ru ? "\n\nАрхив также меняет общие настройки локального Premium и доступа к иконкам для всей установки." : "\n\nThis archive also changes installation-wide Local Premium and app icon access settings."
}

private func jerkgramCompleteArchiveImportPresentation(_ settings: JerkgramSettingsSnapshot, context: AccountContext) throws {
    let _: Void = try jerkgramArchiveWait { completion in
        Queue.mainQueue().async {
            do {
                try jerkgramRequireArchiveAccess(context.account)
                let id = settings.accountPeerId
                for (key, value) in settings.globalToggles ?? [:] {
                    UserDefaults.standard.set(value, forKey: key)
                    if key == JerkgramLocalPremiumPolicy.preferenceKey { JerkgramLocalPremiumPolicy.update(masterEnabled: value) }
                }
                if let value = settings.toggles[JerkgramLocalPremiumPolicy.savedTagsKey] { JerkgramLocalPremiumPolicy.updateTags(accountPeerId: id, enabled: value) }
                if let value = settings.toggles[JerkgramSponsoredContentPolicy.preferenceKey] { JerkgramSponsoredContentPolicy.update(accountPeerId: id, enabled: value) }
                if let value = settings.toggles[JerkgramDefaultFolderSettings.preferenceKey] { JerkgramDefaultFolderSettings.update(accountPeerId: id, enabled: value) }
                if let value = settings.toggles[JerkgramTranslationSettings.preferenceKey] { JerkgramTranslationSettings.update(accountPeerId: id, enabled: value) }
                if let value = settings.stringValues[JerkgramDownloadBoostSettings.preferenceKey] { JerkgramDownloadBoostSettings.update(accountPeerId: id, rawValue: value) }
                jerkgramProjectImportedSettingsToActiveDefaults(settings)
                jerkgramRefreshEffectiveSettingsAfterImport(accountPeerId: settings.accountPeerId)
                jerkgramNotifySettingsImported(accountPeerId: settings.accountPeerId)
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
    }
}

private func jerkgramRestoreImportedLocalFolders(_ settings: JerkgramSettingsSnapshot, context: AccountContext) throws {
    guard let data = settings.localChatFolders else { return }
    guard settings.accountPeerId == context.account.peerId.toInt64() else {
        throw JerkgramArchiveValidationError.unavailableAccount(settings.accountPeerId)
    }
    let backup = try JerkgramLocalChatFolderBackup.decode(data)
    let admission = JerkgramArchiveFolderAdmission()
    guard try jerkgramWaitForFolderTransaction(admission: admission,
        signal: context.engine.peers.restoreLocalChatFolders(backup, admission: admission)) else {
        throw JerkgramArchiveValidationError.unavailableAccount(settings.accountPeerId)
    }
}

private func jerkgramAwaitAppearanceBackup(account: Account) throws -> JerkgramLocalAppearanceStore.ArchiveReadResult {
    let admission = JerkgramArchiveFolderAdmission()
    return try jerkgramWaitForFolderTransaction(admission: admission, signal: JerkgramLocalAppearanceStore.portableBackup(account: account, admission: admission))
}

private func jerkgramPreflightImportedLocalAppearance(_ settings: JerkgramSettingsSnapshot, account: Account) throws {
    guard settings.localAppearance != nil else { return }
    if case .unavailable = try jerkgramAwaitAppearanceBackup(account: account) {
        throw JerkgramArchiveValidationError.unavailableAccount(settings.accountPeerId)
    }
}

private func jerkgramRestoreImportedLocalAppearance(_ settings: JerkgramSettingsSnapshot, account: Account) throws {
    guard let data = settings.localAppearance else { return }
    let backup = try JerkgramLocalAppearanceBackup.decode(data, accountPeerId: account.peerId.toInt64(), testing: account.testingEnvironment)
    let admission = JerkgramArchiveFolderAdmission()
    guard try jerkgramWaitForFolderTransaction(admission: admission, signal: JerkgramLocalAppearanceStore.restorePortableBackup(account: account, backup: backup, admission: admission)) else {
        throw JerkgramArchiveValidationError.unavailableAccount(settings.accountPeerId)
    }
}

private func jerkgramRestoreImportedSavedTags(_ settings: JerkgramSettingsSnapshot, account: Account) throws {
    guard let bytes = settings.localSavedTags else { return }
    let admission = JerkgramArchiveFolderAdmission()
    let result = try jerkgramWaitForFolderTransaction(admission: admission,
        signal: account.importJerkgramLocalSavedTags(bytes, admission: admission)).get()
    if result.deferredMemberships > 0 { throw JerkgramArchivePortableImportError.savedTagsDeferred(result.deferredMemberships) }
}

private func jerkgramExpandedExportManifest(context: AccountContext, root: URL, manifest: JerkgramArchiveManifestV2) throws -> Data {
    let accountId = context.account.peerId.toInt64()
    guard manifest.accounts.count == 1, let account = manifest.accounts.first, account.accountPeerId == accountId else { throw CocoaError(.fileReadCorruptFile) }
    let base = "accounts/\(accountId)"
    let observerRoot = root.appendingPathComponent(base + "/observer", isDirectory: true)
    let observer: JerkgramProfileHistoryArchiveInventory = try jerkgramArchiveWait { completion in
        jerkgramProfileHistoryArchiveExport(account: context.account, directory: observerRoot, completion: completion)
    }
    var files: [JerkgramArchiveFileDescriptor] = []
    var total: Int64 = 0
    func describe(_ relative: String, modifiedAt: Double? = nil) throws {
        guard files.count < 65535 else { throw CocoaError(.fileReadTooLarge) }
        if account.payloads.contains(where: { $0.relativePath == relative }) {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative).path)
            guard ((attributes[.size] as? NSNumber)?.int64Value ?? Int64.max) <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        }
        let (bytes, hash) = try jerkgramArchiveFileDigest(root.appendingPathComponent(relative))
        guard bytes <= JerkgramArchiveV2.maximumUncompressedBytes - total else { throw CocoaError(.fileReadTooLarge) }
        total += bytes
        files.append(JerkgramArchiveFileDescriptor(relativePath: relative, byteCount: bytes, sha256: hash, modifiedAt: modifiedAt))
    }
    for payload in account.payloads { try describe(payload.relativePath) }
    for page in observer.pages { try describe(base + "/observer/" + page.relativePath) }
    let mediaRoot = URL(fileURLWithPath: context.engine.resources.mediaBasePath, isDirectory: true).appendingPathComponent("ghostbase-deleted-media", isDirectory: true)
    try jerkgramWithRetainedMediaQueuePaused {
        let manager = FileManager.default
        guard let rootAttributes = try jerkgramArchiveAttributesIfExists(mediaRoot) else { return }
        guard rootAttributes[.type] as? FileAttributeType == .typeDirectory,
              (try mediaRoot.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        var enumerationFailed = false
        guard let enumeration = manager.enumerator(at: mediaRoot, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey], errorHandler: { _, _ in enumerationFailed = true; return false }) else { throw CocoaError(.fileReadUnknown) }
        for case let url as URL in enumeration {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            guard values.isRegularFile == true else { continue }
            let relative = String(url.path.dropFirst(mediaRoot.path.count + 1))
            // A terminated capture can leave its exact, uncommitted protected
            // scratch. Do not let it block every user backup or claim it is a
            // completed file. Preserve the source bytes for recovery.
            if JerkgramNativeRetainedMediaReference.isUncommittedCaptureStage(relative) { continue }
            try jerkgramArchiveMediaPath(relative)
            let destination = base + "/native-media/" + relative
            let target = root.appendingPathComponent(destination)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: url, to: target)
            try describe(destination, modifiedAt: values.contentModificationDate?.timeIntervalSince1970)
        }
        if enumerationFailed { throw CocoaError(.fileReadUnknown) }
    }
    // Historical canonical media can live under Documents/Jerkgram too.
    // Only explicit same-account event references are eligible; never sweep
    // account/session directories or include unrelated local files.
    let events = try JSONDecoder().decode([JerkgramCanonicalEvent].self, from: Data(contentsOf: root.appendingPathComponent(base + "/events.json")))
    for relative in Set(events.compactMap { $0.payload.mediaRelativePath }).sorted() {
        try jerkgramArchiveCanonicalMediaPath(relative, accountPeerId: accountId)
        let source = try jerkgramArchiveOwnedPath(root: jerkgramCoreRootURL(), relative: relative)
        guard let attributes = try jerkgramArchiveAttributesIfExists(source) else { continue }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadCorruptFile) }
        let destination = base + "/canonical-media/" + String(relative.dropFirst((base + "/").count))
        let target = root.appendingPathComponent(destination)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target)
        try describe(destination)
    }
    let expanded = JerkgramExpandedArchiveManifest(schemaVersion: 3, accountPeerId: accountId, environment: "production", createdAtMs: manifest.createdAtMs, account: account, observer: observer, files: files.sorted { $0.relativePath < $1.relativePath })
    let data = try JSONEncoder().encode(expanded)
    guard data.count <= 4 * 1024 * 1024, Int64(data.count) <= JerkgramArchiveV2.maximumUncompressedBytes - total else { throw CocoaError(.fileReadTooLarge) }
    return data
}

private struct JerkgramExpandedArchiveInput {
    let manifest: JerkgramExpandedArchiveManifest
    let settings: JerkgramSettingsSnapshot
    let retention: JerkgramRetentionConfiguration
    let events: [JerkgramCanonicalEvent]
}

private func jerkgramValidateExpandedArchive(root: URL, manifestData: Data, accountPeerId: Int64) throws -> JerkgramExpandedArchiveInput {
    let decoder = JSONDecoder()
    let manifest = try decoder.decode(JerkgramExpandedArchiveManifest.self, from: manifestData)
    guard manifest.schemaVersion == 3, manifest.environment == nil || manifest.environment == "production", manifest.accountPeerId == accountPeerId, manifest.account.accountPeerId == accountPeerId, manifest.observer.accountPeerId == accountPeerId,
          manifest.files.count <= 65535 else { throw CocoaError(.fileReadCorruptFile) }
    let base = "accounts/\(accountPeerId)"
    let basicPaths: Set<String> = [base + "/settings.json", base + "/retention.json", base + "/events.json"]
    guard Set(manifest.account.payloads.map { $0.relativePath }) == basicPaths,
          manifest.account.payloads.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
    var expected = basicPaths
    for (index, page) in manifest.observer.pages.enumerated() {
        guard page.relativePath == String(format: "page-%06d.json", index) else { throw CocoaError(.fileReadCorruptFile) }
        expected.insert(base + "/observer/" + page.relativePath)
    }
    var seen = Set<String>()
    var total = Int64(manifestData.count)
    var mediaPaths = Set<String>()
    for file in manifest.files {
        try JerkgramArchiveV2.validateRelativePath(file.relativePath)
        if basicPaths.contains(file.relativePath), file.byteCount > 64 * 1024 * 1024 { throw CocoaError(.fileReadTooLarge) }
        guard seen.insert(file.relativePath).inserted, file.byteCount >= 0, file.sha256.count == 64,
              file.sha256.allSatisfy({ $0.isHexDigit }), file.modifiedAt?.isFinite ?? true else { throw CocoaError(.fileReadCorruptFile) }
        if file.relativePath.hasPrefix(base + "/native-media/") {
            let relative = String(file.relativePath.dropFirst((base + "/native-media/").count))
            try jerkgramArchiveMediaPath(relative)
            mediaPaths.insert(file.relativePath)
        } else if file.relativePath.hasPrefix(base + "/canonical-media/") {
            let relative = String(file.relativePath.dropFirst((base + "/canonical-media/").count))
            try JerkgramArchiveV2.validateRelativePath(relative)
            mediaPaths.insert(file.relativePath)
        } else if !expected.contains(file.relativePath) { throw CocoaError(.fileReadCorruptFile) }
        let (bytes, hash) = try jerkgramArchiveFileDigest(root.appendingPathComponent(file.relativePath))
        guard bytes == file.byteCount, hash == file.sha256.lowercased(), bytes <= JerkgramArchiveV2.maximumUncompressedBytes - total else { throw CocoaError(.fileReadCorruptFile) }
        total += bytes
    }
    guard seen == expected.union(mediaPaths) else { throw CocoaError(.fileReadCorruptFile) }
    // Every regular extracted file must be declared; directories contain no data.
    var extracted = Set<String>()
    guard let enumeration = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { throw CocoaError(.fileReadCorruptFile) }
    for case let url as URL in enumeration {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        if values.isRegularFile == true { extracted.insert(String(url.path.dropFirst(root.path.count + 1))) }
    }
    guard extracted == seen.union(["manifest.json"]) else { throw CocoaError(.fileReadCorruptFile) }
    var payloads: [String: Data] = [:]
    for path in basicPaths {
        // JSON payloads are already covered by the global streamed byte bound.
        payloads[path] = try Data(contentsOf: root.appendingPathComponent(path))
    }
    let basicManifest = JerkgramArchiveManifestV2(createdAtMs: manifest.createdAtMs, accounts: [manifest.account])
    try JerkgramArchiveV2.validateExtractedPayloads(manifest: basicManifest, payloads: payloads)
    let settings = try decoder.decode(JerkgramSettingsSnapshot.self, from: payloads[base + "/settings.json"]!)
    try jerkgramValidatePortableSettings(settings)
    let retention = try decoder.decode(JerkgramRetentionConfiguration.self, from: payloads[base + "/retention.json"]!)
    let events = try decoder.decode([JerkgramCanonicalEvent].self, from: payloads[base + "/events.json"]!)
    try JerkgramArchiveV2.validateAccountPayloads(accountPeerId: accountPeerId, settings: settings, retention: retention, events: events)
    for event in events {
        if let path = event.payload.mediaRelativePath {
            try jerkgramArchiveCanonicalMediaPath(path, accountPeerId: accountPeerId)
        }
    }
    let canonicalReferences = Set(events.compactMap { $0.payload.mediaRelativePath }.map {
        base + "/canonical-media/" + String($0.dropFirst((base + "/").count))
    })
    guard mediaPaths.filter({ $0.hasPrefix(base + "/canonical-media/") }).allSatisfy({ canonicalReferences.contains($0) }) else { throw CocoaError(.fileReadCorruptFile) }
    // Cross-check page sizes against the inventory consumed by the SQL codec.
    let descriptors = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.relativePath, $0) })
    for page in manifest.observer.pages {
        guard descriptors[base + "/observer/" + page.relativePath]?.byteCount == page.byteCount else { throw CocoaError(.fileReadCorruptFile) }
    }
    let portable = try JerkgramNativeHistoryPortableMerge(accountPeerId: accountPeerId, canonical: events)
    // Legacy v3 already carried exact native media bytes. Add a detached
    // logical reference on import, so a missing native row is not a dead end.
    let nativePrefix = base + "/native-media/"
    for descriptor in manifest.files where descriptor.relativePath.hasPrefix(nativePrefix) && descriptor.byteCount > 0 {
        let relative = String(descriptor.relativePath.dropFirst(nativePrefix.count))
        // Old non-canonical folder names can be retained as files without
        // inventing an identity. Do not silently guess a message reference.
        guard let reference = try? JerkgramNativeRetainedMediaReference(relativePath: relative,
            byteCount: descriptor.byteCount, sha256: descriptor.sha256.lowercased()),
            reference.namespace == Namespaces.Message.Cloud,
            PeerId(reference.chatPeerId).namespace != Namespaces.Peer.SecretChat else { continue }
        try portable.includeMedia(reference)
    }
    try jerkgramValidatePortableMediaEvents(portable.events, accountPeerId: accountPeerId)
    return JerkgramExpandedArchiveInput(manifest: manifest, settings: settings, retention: retention, events: portable.events)
}

private func jerkgramImportExpandedArchive(context: AccountContext, controller: ViewController, presentationData: PresentationData, root: URL, data: Data, operation: JerkgramArchiveOperation) throws {
    let accountId = context.account.peerId.toInt64()
    let input = try jerkgramValidateExpandedArchive(root: root, manifestData: data, accountPeerId: accountId)
    let recoveryNotice = jerkgramArchiveRecoveryNotice(account: context.account, ru: presentationData.strings.jerkgram.languageCode.hasPrefix("ru"))
    let fingerprint = jerkgramArchiveManifestFingerprint(data)
    Queue.mainQueue().async {
        let strings = presentationData.strings.jerkgram
        let ru = strings.languageCode.hasPrefix("ru")
        let alert = textAlertController(context: context, title: strings.importArchive,
            text: strings.importSettingsConfirmation(accountId) + recoveryNotice + (input.manifest.environment == nil ? jerkgramLegacyArchiveEnvironmentNotice(ru: ru) : "") + jerkgramArchiveGlobalSettingsNotice(input.settings, ru: ru) + (ru ? "\n\nИстория и медиа добавляются к существующим данным. При прерывании повторите импорт этого архива." : "\n\nHistory and media are added to existing data. If interrupted, import this archive again."), actions: [
                TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: { operation.finish() }),
                TextAlertAction(type: .defaultAction, title: strings.importSettings, action: {
                    Queue.concurrentDefaultQueue().async {
                        defer { operation.finish() }
                        do {
                            try jerkgramRequireArchiveAccess(context.account)
                            try JerkgramCaptureRecorder.flushSynchronously(accountPeerId: accountId)
                            try jerkgramRequireArchiveAccess(context.account)
                            try jerkgramPreflightImportedLocalAppearance(input.settings, account: context.account)
                            _ = try JerkgramUserDefaultsSnapshotStore().snapshot(accountPeerId: accountId)
                            let journal = try jerkgramArchiveJournal()
                            var intent = try journal.beginConfirmed(owner: jerkgramArchiveJournalOwner(context.account), manifestSHA256: fingerprint)
                            let store = JerkgramJSONLEventStore(rootURL: jerkgramCoreRootURL())
                            let mediaRoot = URL(fileURLWithPath: context.engine.resources.mediaBasePath, isDirectory: true).appendingPathComponent("ghostbase-deleted-media", isDirectory: true)
                            let prefix = "accounts/\(accountId)/native-media/"
                            let canonicalPrefix = "accounts/\(accountId)/canonical-media/"
                            let files = input.manifest.files.filter { $0.relativePath.hasPrefix(prefix) || $0.relativePath.hasPrefix(canonicalPrefix) }
                            func destination(_ file: JerkgramArchiveFileDescriptor) throws -> URL {
                                if file.relativePath.hasPrefix(prefix) {
                                    return try jerkgramArchiveOwnedPath(root: mediaRoot, relative: String(file.relativePath.dropFirst(prefix.count)))
                                }
                                let relative = "accounts/\(accountId)/" + String(file.relativePath.dropFirst(canonicalPrefix.count))
                                return try jerkgramArchiveOwnedPath(root: jerkgramCoreRootURL(), relative: relative)
                            }
                            let _: Void = try jerkgramArchiveWait { completion in
                                jerkgramProfileHistoryArchiveImport(account: context.account, directory: root.appendingPathComponent("accounts/\(accountId)/observer"), inventory: input.manifest.observer,
                                    withOtherStoresExclusiveAccess: { body in
                                        do {
                                            try jerkgramWithRetainedMediaQueuePaused {
                                                try jerkgramRequireArchiveAccess(context.account)
                                                // SQL executes on its original session queue.
                                                // Publish retention before native cleanup resumes.
                                                try body()
                                                try jerkgramRequireArchiveAccess(context.account)
                                                try JerkgramUserDefaultsSnapshotStore().merge(input.settings)
                                                try JerkgramRetentionRuntime.save(input.retention)
                                            }
                                        }
                                    },
                                    commitOtherStores: {
                                        do {
                                            do {
                                                let manager = FileManager.default
                                                // Validate every existing destination before any append/copy.
                                                if manager.fileExists(atPath: mediaRoot.path), (try mediaRoot.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw CocoaError(.fileReadCorruptFile) }
                                                for file in files {
                                                    let target = try destination(file)
                                                    let folder = target.deletingLastPathComponent()
                                                    if manager.fileExists(atPath: folder.path), (try folder.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw CocoaError(.fileReadCorruptFile) }
                                                    if manager.fileExists(atPath: target.path) {
                                                        let (bytes, hash) = try jerkgramArchiveFileDigest(target)
                                                        guard bytes == file.byteCount, hash == file.sha256.lowercased() else { throw CocoaError(.fileReadCorruptFile) }
                                                    }
                                                }
                                                try jerkgramRequireArchiveAccess(context.account)
                                                try store.mergeArchiveEvents(accountPeerId: accountId, events: input.events)
                                                for file in files {
                                                    let target = try destination(file)
                                                    guard !manager.fileExists(atPath: target.path) else { continue }
                                                    try jerkgramRequireArchiveAccess(context.account)
                                                    try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                                                    try jerkgramArchiveProtectPersistentMedia(target.deletingLastPathComponent())
                                                    // Publish directly from disposable, already validated staging.
                                                    // No persistent random .import file survives a killed process.
                                                    let staged = try jerkgramArchiveOwnedPath(root: root, relative: file.relativePath)
                                                    try jerkgramArchiveProtectPersistentMedia(staged)
                                                    if let modified = file.modifiedAt { try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: staged.path) }
                                                    try manager.moveItem(at: staged, to: target)
                                                }
                                            }
                                        }
                                    },
                                    // Additive history/files survive failure. SQL rolls back its own
                                    // transaction; retry deduplicates the already imported portion.
                                    rollbackOtherStores: {}, completion: completion)
                            }
                            intent = try journal.advance(intent, to: .storesApplied)
                            try jerkgramRequireArchiveAccess(context.account)
                            try jerkgramRestoreImportedLocalFolders(input.settings, context: context)
                            try jerkgramRestoreImportedLocalAppearance(input.settings, account: context.account)
                            try jerkgramCompleteArchiveImportPresentation(input.settings, context: context)
                            try jerkgramRestoreImportedSavedTags(input.settings, account: context.account)
                            intent = try journal.advance(intent, to: .foldersApplied)
                            try journal.finish(intent)
                        } catch {
                            let detail = (error as? JerkgramArchivePortableImportError).map { _ in "\n\n" + jerkgramLocalizedArchiveError(error, context: context) } ?? ""
                            jerkgramPresentArchiveImportError(context: context, controller: controller, presentationData: presentationData,
                                text: (ru ? "Импорт не завершён. Существующая история сохранена; часть данных архива могла быть добавлена. Повторите импорт того же файла." : "Import did not finish. Existing history is preserved; some archive data may have been added. Import the same file again.") + detail)
                        }
                    }
                })
            ])
        controller.present(alert, in: .window(.root), with: nil)
    }
}
