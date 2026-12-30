import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import PresentationDataUtils
import AccountContext
import AppBundle
import ContextUI
import OverlayStatusController
import SaveToCameraRoll
import UndoUI

private func purchasedMedia(message: EngineRawMessage, subject: GalleryMediaSubject?, peerProtected: Bool) -> EngineRawMedia? {
    guard !peerProtected, !message.isCopyProtected(), !message.containsSecretMedia,
          message.id.namespace == Namespaces.Message.Cloud, message.id.peerId.namespace != Namespaces.Peer.SecretChat,
          message.flags.contains(.Incoming), message.minAutoremoveOrClearTimeout == nil,
          message.restrictedContentAttribute == nil,
          !message.attributes.contains(where: { ($0 as? JerkgramMessageAttribute)?.isDeleted == true }),
          let content = message.paidContent, content.amount > 0 else { return nil }

    guard paidMediaIndexForSubject(subject) != nil || (subject == nil && content.extendedMedia.count == 1),
          let media = paidGalleryItem(content, subject: subject), media.id != nil else { return nil }
    if let image = media as? TelegramMediaImage, !image.representations.isEmpty { return image }
    if let file = media as? TelegramMediaFile, file.isVideo && !file.isInstantVideo { return file }
    return nil
}

func purchasedMediaSaveAction(context: AccountContext, message: EngineRawMessage, subject: GalleryMediaSubject?,
        peerProtected: Bool, displayed: EngineRawMedia, controller: @escaping () -> ViewController?) -> ContextMenuItem? {
    guard let media = purchasedMedia(message: message, subject: subject, peerProtected: peerProtected),
          media.isEqual(to: displayed) else { return nil }
    let data = context.sharedContext.currentPresentationData.with { $0 }
    let video = media is TelegramMediaFile
    let title = video ? data.strings.Gallery_MenuSaveToGallery : data.strings.Gallery_SaveImage
    return .action(ContextMenuActionItem(text: title, icon: { theme in
        generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Download"), color: theme.contextMenu.primaryColor)
    }, action: { _, dismiss in
        dismiss(.default)
        guard let host = controller() else { return }
        let shared = context.sharedContext
        let current = combineLatest(queue: .mainQueue(), shared.activeAccountContexts, shared.appLockContext.isPasscodeLocked)
        |> map { accounts, locked in !locked && accounts.primary?.account === context.account }
        |> distinctUntilChanged
        |> then(.single(false))
        let validate = {
            return context.engine.messages.readablePaidMessage(message.id, settings: context.currentContentSettings.with { $0 })
            |> map { row -> Bool in
                guard let row, row.stableId == message.stableId else { return false }
                return purchasedMedia(message: row, subject: subject, peerProtected: peerProtected)?.isEqual(to: media) == true
            }
            |> deliverOnMainQueue
        }
        let task = MetaDisposable()
        let loading = OverlayStatusController(theme: data.theme, type: .loading(cancelled: {
            task.dispose()
        }))
        host.present(loading, in: .window(.root))
        let save = current
        |> mapToSignal { active -> Signal<Bool?, NoError> in
            guard active else { return .single(nil) }
            return validate()
            |> mapToSignal { valid -> Signal<Bool, NoError> in
                guard valid else { return .single(false) }
                return saveGalleryResourceToPhotos(context: context, userLocation: .peer(message.id.peerId),
                    mediaReference: .message(message: MessageReference(message), media: media), validate: validate)
            }
            |> deliverOnMainQueue
            |> map { Optional($0) }
        }
        |> take(1)
        |> afterDisposed { [weak loading] in
            Queue.mainQueue().async { [weak loading] in loading?.dismiss() }
        }
        task.set(save.start(next: { [weak host] saved in
            guard let saved else { return }
            let content: UndoOverlayContent
            if saved {
                content = .mediaSaved(text: video ? data.strings.Gallery_VideoSaved : data.strings.Gallery_ImageSaved)
            } else {
                let text = data.strings.baseLanguageCode.hasPrefix("ru") ? "Не удалось сохранить в Фото" : "Could not save to Photos"
                content = .info(title: nil, text: text, timeout: nil, customUndoText: nil)
            }
            host?.present(UndoOverlayController(presentationData: data, content: content, action: { _ in false }), in: .window(.root))
        }))
    }))
}
