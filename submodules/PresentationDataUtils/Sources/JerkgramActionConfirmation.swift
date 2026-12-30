import Foundation
import AccountContext
import AlertComponent
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData

/// A confirmation belongs to one foreground account and one user gesture.
/// A second tap must never queue another call behind the visible alert.
public enum JerkgramActionConfirmation {
    case call(isVideo: Bool)
    case story
    case burnMedia(isViewOnce: Bool)

    private static weak var current: AlertScreen?

    /// Owned by the presented alert's dismissal callback, never by the
    /// account. A window can drop an alert before its component is mounted.
    /// In that case UIKit may release the callback without invoking it.
    private final class PendingDecision {
        private var completion: ((Bool) -> Void)?

        init(_ completion: @escaping (Bool) -> Void) {
            self.completion = completion
        }

        func resolve(_ approved: Bool) {
            guard let completion = self.completion else { return }
            self.completion = nil
            // Let the root presentation surface finish removing the alert
            // before a viewer or a microphone permission prompt can appear.
            Queue.mainQueue().justDispatch { completion(approved) }
        }

        func cancel() {
            self.completion = nil
        }

        deinit {
            self.resolve(false)
        }
    }

    public func request(context: AccountContext, peer: EnginePeer) -> Signal<Bool, NoError> {
        let shared = context.sharedContext
        let primary = shared.activeAccountContexts
        |> map { [weak context] accounts -> Bool in
            guard let context else { return false }
            return accounts.primary === context
        }
        return combineLatest(primary, shared.applicationBindings.applicationIsActive, shared.appLockContext.isPasscodeLocked)
        |> map { isPrimary, active, locked in isPrimary && active && !locked }
        |> distinctUntilChanged
        |> deliverOnMainQueue
        |> mapToSignal { [weak context] valid -> Signal<Bool, NoError> in
            guard valid, let context else { return .single(false) }
            return self.present(context: context, peer: peer)
        }
        |> take(1)
    }

    private func present(context: AccountContext, peer: EnginePeer) -> Signal<Bool, NoError> {
        return Signal { [weak context] subscriber in
            guard let context, let window = context.sharedContext.mainWindow, Self.current == nil else {
                subscriber.putNext(false)
                subscriber.putCompletion()
                return EmptyDisposable
            }
            let data = context.sharedContext.currentPresentationData.with { $0 }
            let ru = data.strings.jerkgram.languageCode.hasPrefix("ru")
            let title: String
            let action: String
            var detail = peer.compactDisplayTitle
            var destructive = false
            switch self {
            case let .call(isVideo):
                if isVideo {
                    title = ru ? "Начать видеозвонок?" : "Start a video call?"
                } else {
                    title = ru ? "Позвонить?" : "Start a voice call?"
                }
                action = ru ? "Позвонить" : "Call"
            case .story:
                title = ru ? "Посмотреть историю?" : "View story?"
                action = ru ? "Посмотреть" : "View"
            case let .burnMedia(isViewOnce):
                title = ru ? "Сжечь медиа?" : "Burn media?"
                action = ru ? "Сжечь" : "Burn"
                destructive = true
                if isViewOnce {
                    detail = ru
                        ? "Отправитель получит отметку о просмотре без открытия медиа, даже в режиме призрака. Отменить это действие нельзя."
                        : "The sender will get a read receipt without opening the media, even in Ghost Mode. You can’t undo this."
                } else {
                    detail = ru
                        ? "Отправитель получит отметку о просмотре без открытия медиа, даже в режиме призрака. Запустится таймер удаления. Остановить его нельзя."
                        : "The sender will get a read receipt without opening the media, even in Ghost Mode. The deletion timer will start and can’t be stopped."
                }
            }
            var choice: Bool?
            let alert = AlertScreen(
                title: title,
                text: detail,
                actions: [
                    AlertScreen.Action(title: data.strings.Common_Cancel, type: .default, action: {
                        if choice == nil { choice = false }
                    }),
                    AlertScreen.Action(title: action, type: destructive ? .destructive : .generic, action: {
                        if choice == nil { choice = true }
                    })
                ],
                updatedPresentationData: (initial: data, signal: context.sharedContext.presentationData)
            )
            Self.current = alert
            let decision = PendingDecision { approved in
                subscriber.putNext(approved)
                subscriber.putCompletion()
            }
            alert.dismissed = { [weak alert] outside in
                guard let alert, Self.current === alert else { return }
                Self.current = nil
                decision.resolve(choice == true && !outside)
            }
            window.present(alert, on: .root)
            return ActionDisposable { [weak alert, weak decision] in
                Queue.mainQueue().async {
                    guard let alert, Self.current === alert else { return }
                    Self.current = nil
                    decision?.cancel()
                    alert.dismissed = nil
                    alert.dismiss()
                }
            }
        }
    }
}
