import TelegramCore
import Foundation
import Display
import AlertUI
import AccountContext
import SwiftSignalKit
import TelegramPresentationData
import AlertComponent
import UndoUI

public func textAlertController(
    context: AccountContext,
    updatedPresentationData: (initial: PresentationData, signal: Signal<PresentationData, NoError>)? = nil,
    forceTheme: PresentationTheme? = nil,
    title: String?,
    text: String,
    actions: [TextAlertAction],
    actionLayout: TextAlertContentActionLayout = .horizontal,
    allowInputInset: Bool = true,
    parseMarkdown: Bool = false,
    dismissOnOutsideTap: Bool = true,
    linkAction: (([NSAttributedString.Key: Any], Int) -> Void)? = nil
) -> ViewController {
    return textAlertController(sharedContext: context.sharedContext, updatedPresentationData: updatedPresentationData, forceTheme: forceTheme, title: title, text: text, actions: actions, actionLayout: actionLayout, allowInputInset: allowInputInset, parseMarkdown: parseMarkdown, dismissOnOutsideTap: dismissOnOutsideTap, linkAction: linkAction)
}

public func textAlertController(
    sharedContext: SharedAccountContext,
    updatedPresentationData: (initial: PresentationData, signal: Signal<PresentationData, NoError>)? = nil,
    forceTheme: PresentationTheme? = nil,
    title: String?,
    text: String,
    actions: [TextAlertAction],
    actionLayout: TextAlertContentActionLayout = .horizontal,
    allowInputInset: Bool = true,
    parseMarkdown: Bool = false,
    dismissOnOutsideTap: Bool = true,
    linkAction: (([NSAttributedString.Key: Any], Int) -> Void)? = nil
) -> ViewController {
    var presentationData = updatedPresentationData?.initial ?? sharedContext.currentPresentationData.with { $0 }
    if let forceTheme {
        presentationData = presentationData.withUpdated(theme: forceTheme)
    }
    let updatedPresentationDataSignal = (updatedPresentationData?.signal ?? sharedContext.presentationData) |> map {
        presentationData in
        var presentationData = presentationData
        if let forceTheme = forceTheme {
            presentationData = presentationData.withUpdated(theme: forceTheme)
        }
        return presentationData
    }
    
    let mappedActions: [AlertScreen.Action] = actions.map { action in
        let mappedType: AlertScreen.Action.ActionType
        switch action.type {
        case .genericAction:
            mappedType = .generic
        case .defaultAction:
            mappedType = .default
        case .destructiveAction:
            mappedType = .destructive
        case .defaultDestructiveAction:
            mappedType = .defaultDestructive
        }
        return AlertScreen.Action(
            title: action.title,
            type: mappedType,
            action: action.action
        )
    }
    
    let controller = AlertScreen(
        configuration: AlertScreen.Configuration(
            actionAlignment: actionLayout == .vertical ? .vertical : .default,
            dismissOnOutsideTap: dismissOnOutsideTap,
            allowInputInset: allowInputInset
        ),
        title: title,
        text: text,
        textAction: { attributes in
            linkAction?(attributes, 0)
        },
        actions: mappedActions,
        updatedPresentationData: (initial: presentationData, signal: updatedPresentationDataSignal)
    )
    return controller
}

public func richTextAlertController(
    context: AccountContext,
    title: NSAttributedString?,
    text: NSAttributedString,
    actions: [TextAlertAction],
    actionLayout: TextAlertContentActionLayout = .horizontal,
    allowInputInset: Bool = true,
    dismissAutomatically: Bool = true
) -> AlertController {
    return richTextAlertController(alertContext: AlertControllerContext(theme: AlertControllerTheme(presentationData: context.sharedContext.currentPresentationData.with { $0 }), themeSignal: context.sharedContext.presentationData |> map { presentationData in AlertControllerTheme(presentationData: presentationData) }), title: title, text: text, actions: actions, actionLayout: actionLayout, allowInputInset: allowInputInset, dismissAutomatically: dismissAutomatically)
}

public func textWithEntitiesAlertController(
    context: AccountContext,
    title: NSAttributedString?,
    text: NSAttributedString,
    actions: [TextAlertAction],
    actionLayout: TextAlertContentActionLayout = .horizontal,
    allowInputInset: Bool = true,
    dismissAutomatically: Bool = true
) -> AlertController {
    return textWithEntitiesAlertController(
        alertContext: AlertControllerContext(
            theme: AlertControllerTheme(presentationData: context.sharedContext.currentPresentationData.with { $0 }),
            themeSignal: context.sharedContext.presentationData |> map { presentationData in AlertControllerTheme(presentationData: presentationData) }
        ),
        title: title,
        text: text,
        actions: actions,
        actionLayout: actionLayout,
        allowInputInset: allowInputInset,
        dismissAutomatically: dismissAutomatically
    )
}


public func canRetainConversation(context: AccountContext, peer: EnginePeer) -> Bool {
    guard case let .user(user) = peer, user.botInfo == nil, !peer.isDeleted,
          peer.id != context.account.peerId, !peer.id.isReplies, !peer.id.isAnonymousSavedMessages else { return false }
    return true
}

public func retainedConversationTitle(strings: PresentationStrings, peerName: String) -> String {
    let peerName = retainedConversationName(peerName)
    if strings.baseLanguageCode.hasPrefix("ru") {
        return peerName.isEmpty ? "Удалить у собеседника" : "Удалить у «\(peerName)»"
    }
    return peerName.isEmpty ? "Delete for the other person" : "Delete for \(peerName)"
}

private func retainedConversationName(_ raw: String) -> String {
    let name = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard name.unicodeScalars.contains(where: {
        !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint &&
        $0.properties.generalCategory != .format && $0.value != 0x2800
    }) else { return "" }
    return name.count > 20 ? String(name.prefix(19)) + "…" : name
}

private final class RetainedHistoryProgress {
    private var generation = 0
    private weak var panel: UndoOverlayController?
    private var latest: String?

    func update(_ text: String) {
        latest = text
        panel?.content = .info(title: nil, text: text, timeout: .infinity, customUndoText: nil)
    }

    func stop() {
        generation += 1
        latest = nil
        panel?.dismiss()
        panel = nil
    }

    func show(_ text: String, context: AccountContext, present: @escaping (ViewController) -> Void) {
        stop()
        let token = generation
        Queue.mainQueue().after(0.45) { [weak self] in
            guard let self, self.generation == token else { return }
            let panel = UndoOverlayController(presentationData: context.sharedContext.currentPresentationData.with { $0 },
                content: .info(title: nil, text: self.latest ?? text, timeout: .infinity, customUndoText: nil), action: { _ in false })
            self.panel = panel
            present(panel)
        }
    }
}

private func retainedHistoryFailure(_ phase: String, ru: Bool) -> String {
    let code = phase.split(separator: "-").contains("ONCE") ? "ONCE" : (phase.split(separator: "-").last.map(String.init) ?? phase)
    let reason: String
    switch code {
    case "PROTECTED", "RESTRICTED":
        reason = ru ? "В истории есть сообщения с ограничениями на копирование или просмотр." : "Some messages have viewing or copying restrictions."
    case "EXPIRED":
        reason = ru ? "В истории есть истёкшее вложение. Telegram больше не передаёт оригинал. Удаление не начато." : "An attachment has expired and Telegram no longer returns the original. Deletion was not started."
    case "PREVIEW":
        reason = ru ? "Доступно только превью платного вложения. Полную копию сохранить нельзя." : "Only a paid media preview is available. The original cannot be preserved."
    case "INVALIDTTL":
        reason = ru ? "Telegram вернул некорректный таймер сообщения. История осталась у обоих." : "Telegram returned an invalid message timer. Both people still have their history."
    case "INCOMPLETE":
        switch phase {
        case "SNAPSHOT-INCOMPLETE":
            reason = ru ? "Копия сообщения на устройстве отличается от оригинала. История осталась у обоих." : "A message on this device did not match the original. Both people still have their history."
        case "VERIFY-INCOMPLETE":
            reason = ru ? "Не удалось проверить ранее сохранённую копию сообщения. История осталась у обоих." : "A previously saved message could not be verified. Both people still have their history."
        default:
            reason = ru ? "Не удалось прочитать сообщение из Telegram целиком. Повторите попытку после синхронизации." : "A message from Telegram could not be read in full. Try again after the chat syncs."
        }
    case "ONCE":
        reason = ru ? "В чате есть одноразовое вложение. Его нельзя сохранить, поэтому история останется у обоих." : "This chat contains a view-once attachment. It cannot be saved, so both people will keep their history."
    case "EMPTY":
        reason = ru ? "В этом чате нет сообщений, которые можно сохранить. История останется у обоих." : "No messages in this chat can be saved. Both people will keep their history."
    case "SECRET", "TIMER", "TTL", "EPHEMERAL", "AUTOCLEAR":
        reason = ru ? "В истории есть временные сообщения или медиа с таймером. Бессрочную копию создать нельзя." : "This chat has temporary messages or timed media. A permanent copy cannot be made."
    case "UNSUPPORTED", "NAMESPACE":
        reason = ru ? "Не все сообщения этого чата можно сохранить в исходном виде." : "Some messages cannot be preserved in their original form."
    case "INDEXREAD":
        reason = ru ? "Не удалось прочитать индекс локальной истории. Удаление не начато." : "Could not read the local history index. Deletion was not started."
    case "INDEXOWNER":
        reason = ru ? "Не удалось подтвердить аккаунт или формат записи в индексе. История осталась у обоих." : "Could not verify the account or format of an index entry. Both people still have their history."
    case "INDEXROW":
        reason = ru ? "Сообщение изменилось или стало недоступно при проверке индекса. Повторите после синхронизации." : "A message changed or became unavailable while checking the index. Retry after sync."
    case "INDEXHISTORY":
        reason = ru ? "Индекс не соответствует ранее сохранённой истории сообщения. Копия не перезаписана." : "The index does not match the saved message history. The copy was not overwritten."
    case "INDEX":
        reason = ru ? "Не удалось записать индекс локальной копии. Запрос в Telegram не отправлен." : "Could not index the local copy. No request was sent to Telegram."
    case "OMISSIONS":
        reason = ru ? "Изменился список сообщений без копии. Проверьте его ещё раз." : "The set of messages without a copy changed. Review it again."
    case "PAYLOAD":
        if phase == "RECHECK-PAYLOAD" {
            reason = ru ? "При повторной проверке история в Telegram изменилась. Запрос на удаление не отправлен." : "The Telegram history changed during verification. No deletion request was sent."
        } else {
            reason = ru ? "Содержимое сообщения на устройстве отличается от проверенной копии. Запрос не отправлен." : "A message on this device differs from the verified copy. No request was sent."
        }
    case "COUNT", "MISSING", "DUPLICATE", "EXTRA":
        reason = ru ? "Список сообщений изменился. Проверьте историю и повторите удаление." : "The list of messages changed. Check the history and try again."
    case "STAGE":
        reason = ru ? "Не удалось записать сообщения в локальную базу. Повторите после синхронизации." : "Could not stage messages locally. Retry after the chat syncs."
    case "FETCH":
        reason = ru ? "Не удалось сохранить ни одного сообщения с вложением. История осталась у обоих." : "No messages with attachments could be saved. Both people still have their history."
    case "INVENTORY":
        reason = ru ? "Размеры или состав вложений не совпадают с локальной копией." : "Attachment sizes or contents differ from the local copy."
    case "ORIGIN":
        reason = ru ? "Не удалось сверить вложение с оригиналом в Telegram. История осталась у обоих." : "Could not verify an attachment against Telegram. Both people still have their history."
    case "MEDIA":
        reason = ru ? "Не удалось проверить файл локальной копии. История осталась у обоих." : "Could not verify a local file. Both people still have their history."
    case "PUBLISH":
        reason = ru ? "Не удалось записать проверенные файлы в хранилище. Проверьте свободное место." : "Could not save verified files to storage. Check available space."
    case "RETAINED":
        reason = ru ? "Сообщение уже сохранено локально. Дождитесь окончания синхронизации." : "A message is already retained. Wait for synchronization to finish."
    case "BUSY":
        reason = ru ? "Дождитесь окончания другой операции с данными." : "Wait for the other data operation to finish."
    default:
        reason = ru ? "Не удалось подтвердить сохранение всей истории." : "Could not verify the complete history."
    }
    return reason
}

// Wait for dismissal so a fast local check cannot present the next question
// under the previous one. Outside taps, Escape, timeouts and revocation cancel.
private func retainedHistoryDecision(context: AccountContext, title: String, detail: String,
    cancel: String, proceed: String, revoked: ValuePromise<Bool>,
    present: @escaping (ViewController) -> Void) -> Signal<Bool, NoError> {
    return Signal<Bool, NoError> { subscriber in
        let selection = Atomic<Bool?>(value: nil)
        let answered = Atomic(value: false)
        let answer: (Bool) -> Void = { approved in
            guard !answered.swap(true) else { return }
            subscriber.putNext(approved)
            subscriber.putCompletion()
        }
        let alert = AlertScreen(context: context, configuration: AlertScreen.Configuration(actionAlignment: .vertical, allowInputInset: true),
            title: title, text: detail, actions: [
                AlertScreen.Action(title: cancel, type: .default, action: { _ = selection.modify { $0 ?? false } }),
                AlertScreen.Action(title: proceed, type: .destructive, action: { _ = selection.modify { $0 ?? true } })
            ])
        alert.dismissed = { outside in
            let approved = !outside && selection.with { $0 == true }
            Queue.mainQueue().justDispatch { answer(approved) }
        }
        let watch = (revoked.get() |> filter { $0 } |> take(1) |> deliverOnMainQueue).start(next: { [weak alert] _ in
            answer(false)
            alert?.dismiss()
        })
        if !answered.with({ $0 }) { present(alert) }
        return ActionDisposable { [weak alert] in
            watch.dispose()
            if !answered.swap(true) {
                Queue.mainQueue().async { [weak alert] in alert?.dismiss() }
            }
        }
    } |> runOn(.mainQueue())
}

// The outbox stays empty until the visible countdown completes.
private func retainedHistoryUndo(context: AccountContext, peerName: String, ru: Bool,
    revoked: ValuePromise<Bool>, interrupted: @escaping () -> Void, present: @escaping (ViewController) -> Void) -> Signal<Bool, NoError> {
    return Signal { subscriber in
        let answered = Atomic(value: false)
        let answer: (Bool) -> Void = { proceed in
            guard !answered.swap(true) else { return }
            subscriber.putNext(proceed)
            subscriber.putCompletion()
        }
        let title = ru ? "Удаление у обоих" : "Deleting for both"
        let label = peerName.isEmpty ? title : title + "\n" + peerName
        let overlay = UndoOverlayController(presentationData: context.sharedContext.currentPresentationData.with { $0 },
            content: .removedChat(context: context, title: NSAttributedString(string: label), text: nil),
            action: { value in
                guard value != .info else { return false }
                answer(value == .commit)
                return true
            })
        overlay.cancelOnInterruption = true
        overlay.countdownInterrupted = interrupted
        let watch = (revoked.get() |> filter { $0 } |> take(1) |> deliverOnMainQueue).start(next: { [weak overlay] _ in
            answer(false)
            overlay?.dismiss()
        })
        if !answered.with({ $0 }) { present(overlay) }
        return ActionDisposable { [weak overlay] in
            watch.dispose()
            if !answered.swap(true) {
                Queue.mainQueue().async { [weak overlay] in overlay?.dismiss() }
            }
        }
    } |> runOn(.mainQueue())
}

public func retainedConversationAction(context: AccountContext, peer: EnginePeer, peerName: String,
        present: @escaping (ViewController) -> Void, finish: @escaping () -> Void) -> AlertScreen.Action? {
    guard canRetainConversation(context: context, peer: peer) else { return nil }
    let strings = context.sharedContext.currentPresentationData.with { $0.strings }
    let ru = strings.baseLanguageCode.hasPrefix("ru")
    let peerName = retainedConversationName(peerName)
    let title = retainedConversationTitle(strings: strings, peerName: peerName)
    return AlertScreen.Action(title: title, type: .destructive, action: {
        let account = context.account
        let revision = account.jerkgramArchiveRevision
        let shared = context.sharedContext
        let valid = Atomic(value: true)
        let started = Atomic(value: false)
        let interrupted = Atomic(value: false)
        let progress = RetainedHistoryProgress()
        let revoked = ValuePromise<Bool>(false)
        let current = { valid.with { $0 } && revision != nil && account.jerkgramArchiveRevision == revision }
        typealias Result = (scheduled: Bool, phase: String)
        // Keep watching until the engine settles the journal. Losing the
        // owner even briefly invalidates both confirmations permanently.
        let access = combineLatest(shared.activeAccountContexts, shared.appLockContext.isPasscodeLocked, shared.applicationBindings.applicationInForeground)
        |> map { accounts, locked, foreground in
            foreground && !locked && accounts.primary?.account === account &&
                accounts.accounts.contains(where: { $0.0 == account.id && $0.1.account === account })
        }
        |> distinctUntilChanged
        |> then(.single(false))
        |> deliverOnMainQueue
        |> filter { allowed in
            if !allowed {
                progress.stop()
                _ = valid.swap(false)
                revoked.set(true)
            }
            return !started.swap(true)
        }
        let _ = (access
        |> mapToSignal { allowed -> Signal<Result, NoError> in
            guard allowed else { return .single((false, "CANCELLED")) }
            guard current() else { return .single((false, "ACCESS")) }
            let detail = ru
                ? "История удалится у обоих в Telegram. Копия останется в этом чате на устройстве. Если сохранить всё не получится, мы спросим ещё раз."
                : "Telegram will delete the history for both people. A copy will stay in this chat on this device. If anything cannot be saved, we’ll ask again."
            return retainedHistoryDecision(context: context, title: title, detail: detail, cancel: strings.Common_Cancel,
                proceed: ru ? "Удалить у обоих" : "Delete for both", revoked: revoked, present: present)
            |> timeout(120, queue: .mainQueue(), alternate: .single(false))
            |> mapToSignal { approved -> Signal<Result, NoError> in
                guard approved, current() else { return .single((false, "CANCELLED")) }
                progress.show(ru ? "Подготовка копии…" : "Preparing a copy…", context: context, present: present)
                return context.engine.messages.retainAndRevokeHistory(peerId: peer.id, active: current, confirmOmissions: { kept, skipped, attachments in
                    guard current() else { return .single(false) }
                    let heading = ru ? "Неполная копия" : "Partial copy"
                    let chat = peerName.isEmpty ? "" : (ru ? "Чат с «\(peerName)»\n" : "Chat with \(peerName)\n")
                    let files = attachments == 0 ? "" : (ru
                        ? "\nИз них с недоступными вложениями — \(attachments). Эти сообщения будут потеряны целиком."
                        : "\n\(attachments) have unavailable attachments. These messages will be lost in full.")
                    let warning = ru
                        ? "На устройстве останется \(kept) из \(kept + skipped) сообщений. Без копии — \(skipped).\(files)\n\nВ Telegram история удалится у обоих."
                        : "This device will keep \(kept) of \(kept + skipped) messages. \(skipped) will be lost without a copy.\(files)\n\nTelegram will delete the entire history for both people."
                    return retainedHistoryDecision(context: context, title: heading, detail: chat + warning, cancel: strings.Common_Cancel,
                        proceed: ru ? "Удалить у обоих" : "Delete for both", revoked: revoked, present: { screen in
                            progress.stop()
                            present(screen)
                        })
                }, attachmentProgress: { item, total, checking in
                    Queue.mainQueue().async {
                        let label = checking ? (ru ? "Проверка вложений" : "Checking attachments") : (ru ? "Сохранение вложений" : "Saving attachments")
                        progress.update("\(label) · \(item)/\(total)")
                    }
                }, waitForUndo: {
                    guard current() else { return .single(false) }
                    return retainedHistoryUndo(context: context, peerName: peerName, ru: ru, revoked: revoked, interrupted: { _ = interrupted.swap(true) }, present: { screen in
                        progress.stop()
                        present(screen)
                    })
                    |> deliverOnMainQueue
                    |> map { expired in
                        if expired && current() {
                            progress.show(ru ? "Проверка истории и удаление…" : "Checking and deleting history…", context: context, present: present)
                        }
                        return expired
                    }
                })
            }
        }
        |> take(1)
        |> deliverOnMainQueue).startStandalone(next: { result in
            progress.stop()
            finish()
            guard valid.with({ $0 }) else { return }
            let heading: String
            let detail: String
            if result.scheduled {
                guard current() else { return }
                switch result.phase {
                case "VERIFIED":
                    heading = ru ? "Telegram принял запрос" : "Telegram accepted the request"
                    detail = ru ? "В облачной истории вашего аккаунта старых сообщений больше нет. Копия осталась на этом устройстве." : "The old messages are gone from your account’s cloud history. Your copy remains on this device."
                case "ABSENT":
                    heading = ru ? "История уже пуста" : "History already empty"
                    detail = ru ? "Telegram не вернул старые сообщения для вашего аккаунта. Проверить их удаление у собеседника не удалось. Копия осталась на устройстве." : "Telegram returned no old messages for your account. Deletion for the other person could not be verified. Your copy remains on this device."
                case "QUEUED":
                    heading = ru ? "Удаление в очереди" : "Deletion pending"
                    detail = ru ? "Копия сохранена. Подтверждения от Telegram пока нет. Операция может завершиться позже." : "The local copy is saved. Telegram has not confirmed deletion yet. It may finish later."
                case "DELIVERY-CHECK":
                    heading = ru ? "Удаление не подтверждено" : "Deletion not confirmed"
                    detail = ru ? "Копия сохранена, но повторная проверка истории не прошла. Проверьте чат перед новой попыткой." : "The local copy is saved, but the history check failed. Review the chat before trying again."
                case "REMAINING":
                    heading = ru ? "Удаление не подтверждено" : "Deletion not confirmed"
                    detail = ru ? "После запроса Telegram по-прежнему возвращает записи за этот период. Локальная копия сохранена." : "Telegram still returns entries in this range after the request. The local copy is saved."
                case "UNVERIFIED":
                    heading = ru ? "Не удалось проверить результат" : "Could not verify deletion"
                    detail = ru ? "Telegram принял запрос, но проверить историю не удалось. Локальная копия сохранена." : "Telegram accepted the request, but the history could not be verified. The local copy is saved."
                default:
                    heading = ru ? "Удаление не подтверждено" : "Deletion not confirmed"
                    detail = ru ? "Локальная копия сохранена. Telegram не подтвердил удаление у обоих." : "The local copy is saved. Telegram did not confirm deletion for both people."
                }
            } else {
                heading = ru ? "Удаление не запущено" : "Deletion not started"
                if result.phase == "CANCELLED" || result.phase == "UNDO-TIMEOUT" {
                    guard result.phase == "UNDO-TIMEOUT" || interrupted.with({ $0 }) else { return }
                    detail = ru ? "Отсчёт прерван. Запрос не отправлен." : "The countdown was interrupted. No request was sent."
                } else {
                    detail = retainedHistoryFailure(result.phase, ru: ru)
                }
            }
            present(textAlertController(context: context, title: heading, text: detail, actions: [
                TextAlertAction(type: .defaultAction, title: strings.Common_OK, action: {})
            ]))
        })
    })
}
