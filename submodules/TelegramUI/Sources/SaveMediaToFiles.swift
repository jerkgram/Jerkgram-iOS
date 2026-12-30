import Foundation
import AVFoundation
import Display
import AlertUI
import SwiftSignalKit
import TelegramCore
import AccountContext
import OverlayStatusController
import LegacyMediaPickerUI
import UIKit
import PresentationDataUtils

private func sanitizedFileNameComponent(_ value: String) -> String? {
    let result = (value as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
    if result.isEmpty || result == "." || result == ".." {
        return nil
    }
    return result
}

// Called on the shared worker queue only after the native fetch returns a complete resource.
private func prepareAudioExport(data: EngineMediaResource.ResourceData, media: TelegramMediaFile, isCancelled: () -> Bool) -> PreparedDocumentExport? {
    var title: String?
    var performer: String?
    for attribute in media.attributes {
        if case let .Audio(_, _, titleValue, performerValue, _) = attribute {
            if let titleValue, !titleValue.isEmpty {
                title = titleValue
            }
            if let performerValue, !performerValue.isEmpty {
                performer = performerValue
            }
        }
    }
    var fileExtension = "mp3"
    if let filename = media.fileName {
        if let value = sanitizedFileNameComponent((filename as NSString).pathExtension) {
            fileExtension = value
        }
    }

    let owner = EngineTempBox.shared
    guard let directory = owner.protectedTempDirectory() else { return nil }
    return PreparedDocumentExport(directory: URL(fileURLWithPath: directory.path, isDirectory: true), fileExtension: fileExtension, expectedSize: data.availableSize, releaseDirectory: {
        owner.dispose(directory)
    }, isCancelled: isCancelled, write: { url in
        // Let MediaBox export the complete resource using its own storage policy.
        return data.export(to: url.path, isCancelled: isCancelled)
    }, suggestedName: { audioUrl in
        var nameComponents: [String] = []
        if let title {
            if let performer, let value = sanitizedFileNameComponent(performer) {
                nameComponents.append(value)
            }
            if let value = sanitizedFileNameComponent(title) {
                nameComponents.append(value)
            }
        } else {
            let audioAsset = AVURLAsset(url: audioUrl)
            var artist: String?
            var title: String?
            for data in audioAsset.commonMetadata {
                if data.commonKey == .commonKeyArtist {
                    artist = data.stringValue
                }
                if data.commonKey == .commonKeyTitle {
                    title = data.stringValue
                }
            }
            if let artist, !artist.isEmpty, let value = sanitizedFileNameComponent(artist) {
                nameComponents.append(value)
            }
            if let title, !title.isEmpty, let value = sanitizedFileNameComponent(title) {
                nameComponents.append(value)
            }
            if nameComponents.isEmpty, let filename = media.fileName, let value = sanitizedFileNameComponent((filename as NSString).deletingPathExtension) {
                nameComponents.append(value)
            }
        }
        return nameComponents.isEmpty ? nil : nameComponents.joined(separator: " – ")
    })
}

// The spinner does not consume fractional status. Use the same native fetch
// reference and classification, but terminate on fetch errors as well as EOF.
private func completeAudioResource(context: AccountContext, fileReference: FileMediaReference) -> Signal<EngineMediaResource.ResourceData, NoError> {
    return Signal { subscriber in
        let file = fileReference.media
        let fetch = (context.engine.resources.fetch(
            reference: fileReference.abstract.resourceReference(file.resource),
            userLocation: .other,
            userContentType: MediaResourceUserContentType(file: file)
        )
        |> deliverOnMainQueue).start(error: { _ in
            subscriber.putCompletion()
        })
        let data = (context.engine.resources.data(resource: EngineMediaResource(file.resource), waitUntilFetchStatus: true)
        |> deliverOnMainQueue).start(next: { value in
            if value.isComplete {
                subscriber.putNext(value)
            }
        }, completed: {
            subscriber.putCompletion()
        })
        return ActionDisposable {
            fetch.dispose()
            data.dispose()
        }
    }
}

func saveMediaToFiles(context: AccountContext, fileReference: FileMediaReference, from origin: ViewController?) -> Disposable {
    precondition(Thread.isMainThread)
    guard let origin, origin.viewIfLoaded?.window != nil, !origin.isBeingDismissed else {
        return EmptyDisposable
    }
    let disposable = MetaDisposable()
    let cancelled = Atomic(value: false)
    let progressSignal = Signal<Never, NoError> { [weak origin, weak disposable] _ in
        guard let origin, origin.viewIfLoaded?.window != nil, !origin.isBeingDismissed else {
            disposable?.dispose()
            return EmptyDisposable
        }
        let controller = OverlayStatusController(theme: context.sharedContext.currentPresentationData.with { $0.theme }, type: .loading(cancelled: { [weak disposable] in
            disposable?.dispose()
        }))
        origin.present(controller, in: .window(.root), with: ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
        return ActionDisposable { [weak controller] in
            Queue.mainQueue().async {
                controller?.dismiss()
            }
        }
    }
    |> delay(0.15, queue: Queue.mainQueue())
    let progressDisposable = progressSignal.startStrict()

    let prepared = completeAudioResource(context: context, fileReference: fileReference)
    |> take(1)
    |> mapToSignal { data -> Signal<PreparedDocumentExport?, NoError> in
        return deferred { () -> Signal<PreparedDocumentExport?, NoError> in
            guard !cancelled.with({ $0 }) else { return .complete() }
            return .single(prepareAudioExport(data: data, media: fileReference.media, isCancelled: {
                return cancelled.with { $0 }
            }))
        }
        |> runOn(Queue.concurrentDefaultQueue())
    }
    |> then(.single(nil))
    |> take(1)
    |> deliverOnMainQueue
    |> afterDisposed {
        _ = cancelled.swap(true)
        progressDisposable.dispose()
    }
    disposable.set(prepared.startStrict(next: { [weak origin] export in
        progressDisposable.dispose()
        guard let origin, origin.viewIfLoaded?.window != nil, !origin.isBeingDismissed else { return }
        let current = context.sharedContext.currentPresentationData.with { $0 }
        if let export, export.requestPresentation(from: origin, dark: current.theme.overallDarkAppearance) {
            return
        }
        origin.present(textAlertController(context: context, title: nil, text: current.strings.Login_UnknownError, actions: [TextAlertAction(type: .defaultAction, title: current.strings.Common_OK, action: {})]), in: .window(.root))
    }))
    return disposable
}
