import Foundation
import Camera
import UIKit
import AsyncDisplayKit
import Display
import TelegramCore
import SwiftSignalKit
import TelegramPresentationData
import MediaResources
import LegacyComponents
import AccountContext
import LegacyUI
import ImageCompression
import LocalMediaResources
import AppBundle
import LegacyMediaPickerUI
import ChatPresentationInterfaceState
import ChatSendButtonRadialStatusNode

public final class InstantVideoController: LegacyController, StandalonePresentableController {
    private var captureController: TGVideoMessageCaptureController?
    
    public var onDismiss: ((Bool) -> Void)?
    public var onStop: (() -> Void)?
    public var didStop: (() -> Void)?
    
    private let micLevelValue = ValuePromise<Float>(0.0)
    private let durationValue = ValuePromise<TimeInterval>(0.0)
    public let audioStatus: InstantVideoControllerRecordingStatus

    private var completed = false
    private var dismissed = false
    private var receivedRecording = false
    private var deferredDismiss = false
    fileprivate var recordingStorage: Disposable?

    deinit {
        self.recordingStorage?.dispose()
    }

    fileprivate func beginRecordingDelivery() -> Bool {
        guard !self.receivedRecording, !self.dismissed else { return false }
        self.receivedRecording = true
        return true
    }

    private func didDismissRecording(_ cancelled: Bool) {
        guard !self.dismissed else { return }
        // TGVideoMessageCaptureController invokes onDismiss(false) immediately
        // after finishedWithVideo. Keep the owner until the write completes.
        if !cancelled && self.recordingStorage != nil {
            self.deferredDismiss = true
            return
        }
        self.dismissed = true
        self.recordingStorage?.dispose()
        self.recordingStorage = nil
        self.onDismiss?(cancelled)
    }

    fileprivate func finishRecordingDelivery(_ deliver: () -> Void) {
        guard !self.dismissed, self.recordingStorage != nil else { return }
        self.recordingStorage = nil
        deliver()
        if self.deferredDismiss {
            self.didDismissRecording(false)
        }
    }

    private func dismissRecording(cancelled: Bool) {
        guard !self.dismissed else { return }
        self.dismissed = true
        self.recordingStorage?.dispose()
        self.recordingStorage = nil
        if !self.deferredDismiss {
            self.captureController?.dismiss(cancelled)
        }
    }
    
    override public init(presentation: LegacyControllerPresentation, theme: PresentationTheme?, strings: PresentationStrings? = nil, initialLayout: ContainerViewLayout? = nil) {
        self.audioStatus = InstantVideoControllerRecordingStatus(micLevel: self.micLevelValue.get(), duration: self.durationValue.get())
        
        super.init(presentation: presentation, theme: theme, initialLayout: initialLayout)
        
        self.hasSparseContainerView = true
        self.lockOrientation = true
    }
    
    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func bindCaptureController(_ captureController: TGVideoMessageCaptureController?) {
        self.captureController = captureController
        if let captureController = captureController {
            captureController.view.disablesInteractiveKeyboardGestureRecognizer = true
            captureController.view.disablesInteractiveTransitionGestureRecognizer = true

            captureController.micLevel = { [weak self] (level: CGFloat) -> Void in
                self?.micLevelValue.set(Float(level))
            }
            captureController.onDuration = { [weak self] duration in
                self?.durationValue.set(duration)
            }
            captureController.onDismiss = { [weak self] _, isCancelled in
                self?.didDismissRecording(isCancelled)
            }
            captureController.didStop = { [weak self] in
                guard let self else { return }
                self.didStop?()
            }
            captureController.onStop = { [weak self] in
                self?.onStop?()
            }
        }
    }
    
    public func dismissVideo() {
        self.dismissRecording(cancelled: true)
    }

    public func extractVideoSnapshot() -> UIView? {
        self.captureController?.extractVideoContent()
    }

    public func hideVideoSnapshot() {
        self.captureController?.hideVideoContent()
    }
    
    public func completeVideo() {
        if let captureController = self.captureController, !self.completed {
            self.completed = true
            captureController.complete()
        }
    }

    public func dismissAnimated() {
        self.dismissRecording(cancelled: false)
    }
    
    public func stopVideo() -> Bool {
        if let captureController = self.captureController {
            return captureController.stop()
        }
        return false
    }
    
    public func lockVideo() {
        if let captureController = self.captureController {
            return captureController.setLocked()
        }
    }
    
    public func updateRecordButtonInteraction(_ value: CGFloat) {
        if let captureController = self.captureController {
            captureController.buttonInteractionUpdate(CGPoint(x: value, y: 0.0))
        }
    }
    
    public var isPreparingRecording: Bool {
        return self.receivedRecording && !self.dismissed
    }

    public func send() {
        if let captureController = self.captureController, !self.receivedRecording, !self.dismissed {
            captureController.send()
        }
    }
}

public func legacyInputMicPalette(from theme: PresentationTheme) -> TGModernConversationInputMicPallete {
    let inputPanelTheme = theme.chat.inputPanel
    return TGModernConversationInputMicPallete(dark: theme.overallDarkAppearance, buttonColor: inputPanelTheme.actionControlFillColor, iconColor: inputPanelTheme.actionControlForegroundColor, backgroundColor: theme.rootController.navigationBar.opaqueBackgroundColor, borderColor: inputPanelTheme.panelSeparatorColor, lock: inputPanelTheme.panelControlAccentColor, textColor: inputPanelTheme.primaryTextColor, secondaryTextColor: inputPanelTheme.secondaryTextColor, recording: inputPanelTheme.mediaRecordingDotColor)
}

public func legacyInstantVideoController(theme: PresentationTheme, forStory: Bool, panelFrame: CGRect, context: AccountContext, peerId: EnginePeer.Id, slowmodeState: ChatSlowmodeState?, hasSchedule: Bool, send: @escaping (InstantVideoController, EnqueueMessage?) -> Void, displaySlowmodeTooltip: @escaping (UIView, CGRect) -> Void, presentSchedulePicker: @escaping (@escaping (Int32, Bool) -> Void) -> Void) -> InstantVideoController {
    let isSecretChat = peerId.namespace == Namespaces.Peer.SecretChat
    let options = context.account.jerkgramOptions.current
    let startWithRearCamera = options.contains(.roundVideoRearCamera)
    
    let legacyController = InstantVideoController(presentation: .custom, theme: theme)
    legacyController.supportedOrientations = ViewControllerSupportedOrientations(regularSize: .all, compactSize: .all)
    legacyController.lockOrientation = true
    legacyController.statusBar.statusBarStyle = .Hide
    let baseController = TGViewController(context: legacyController.context)!
    baseController.view.isUserInteractionEnabled = false
    legacyController.bind(controller: baseController)
    legacyController.presentationCompleted = { [weak legacyController, weak baseController] in
        if let legacyController = legacyController, let baseController = baseController {
            legacyController.view.disablesInteractiveTransitionGestureRecognizer = true
            var uploadInterface: LegacyLiveUploadInterface?
            if peerId.namespace != Namespaces.Peer.SecretChat {
                uploadInterface = LegacyLiveUploadInterface(context: context)
            }
            
            var slowmodeValidUntil: Int32 = 0
            if let slowmodeState = slowmodeState, case let .timestamp(timestamp) = slowmodeState.variant {
                slowmodeValidUntil = timestamp
            }
            
            let controller = TGVideoMessageCaptureController(context: legacyController.context, forStory: forStory, startWithRearCamera: startWithRearCamera, assets: TGVideoMessageCaptureControllerAssets(send: PresentationResourcesChat.chatInputPanelSendButtonImage(theme)!, slideToCancel: PresentationResourcesChat.chatInputPanelMediaRecordingCancelArrowImage(theme)!, actionDelete: generateTintedImage(image: UIImage(bundleImageName: "Chat/Input/Accessory Panels/MessageSelectionTrash"), color: theme.chat.inputPanel.panelControlAccentColor))!, transitionInView: {
                return nil
            }, parentController: baseController, controlsFrame: panelFrame, isAlreadyLocked: {
                return false
            }, liveUploadInterface: uploadInterface, pallete: legacyInputMicPalette(from: theme), slowmodeTimestamp: slowmodeValidUntil, slowmodeView: {
                let node = ChatSendButtonRadialStatusView(color: theme.chat.inputPanel.panelControlAccentColor)
                node.slowmodeState = slowmodeState
                return node
            }, canSendSilently: !isSecretChat, canSchedule: hasSchedule, reminder: peerId == context.account.peerId)!
            controller.prefersBuiltInMicrophone = context.account.jerkgramOptions.current.contains(.deviceMicRoundVideo)
            controller.presentScheduleController = { done in
                presentSchedulePicker { time, silentPosting in
                    done?(time, silentPosting)
                }
            }
            controller.finishedWithVideo = { [weak legacyController] videoUrl, previewImage, fileSize, duration, dimensions, liveUploadData, adjustments, isSilent, scheduleTimestamp in
                guard let legacyController, legacyController.beginRecordingDelivery() else {
                    return
                }

                guard let videoUrl = videoUrl else {
                    send(legacyController, nil)
                    return
                }
                
                var finalDuration: Double = duration
                
                var previewRepresentations: [TelegramMediaImageRepresentation] = []
                if let previewImage = previewImage {
                    let resource = LocalFileMediaResource(fileId: Int64.random(in: Int64.min ... Int64.max))
                    let thumbnailSize = dimensions.aspectFitted(CGSize(width: 320.0, height: 320.0))
                    let thumbnailImage = TGScaleImageToPixelSize(previewImage, thumbnailSize)!
                    if let thumbnailData = thumbnailImage.jpegData(compressionQuality: 0.4) {
                        context.engine.resources.storeResourceData(id: EngineMediaResource.Id(resource.id), data: thumbnailData)
                        previewRepresentations.append(TelegramMediaImageRepresentation(dimensions: PixelDimensions(thumbnailSize), resource: resource, progressiveSizes: [], immediateThumbnailData: nil, hasVideo: false, isPersonal: false))
                    }
                }
                
                if let adjustments, adjustments.trimApplied() {
                    let start = adjustments.trimStartValue
                    let end = adjustments.trimEndValue
                    guard start.isFinite, end.isFinite, start >= 0.0, end > start else {
                        send(legacyController, nil)
                        return
                    }
                    finalDuration = end - start
                }
                guard finalDuration.isFinite, finalDuration > 0 else {
                    send(legacyController, nil)
                    return
                }

                let finish: (LocalFileMediaResource?) -> Void = { [weak legacyController] stored in
                    guard let legacyController else { return }
                    let resource: TelegramMediaResource
                    let finalDimensions = TGMediaVideoConverter.dimensions(for: dimensions, adjustments: adjustments, preset: TGMediaVideoConversionPresetVideoMessage)
                    if let stored {
                        resource = stored
                    } else {
                        var resourceAdjustments: VideoMediaResourceAdjustments?
                        if let dict = adjustments?.dictionary(), let data = try? NSKeyedArchiver.archivedData(withRootObject: dict, requiringSecureCoding: false) {
                            let adjustmentsData = EngineMemoryBuffer(data: data)
                            let digest = EngineMemoryBuffer(data: adjustmentsData.md5Digest())
                            resourceAdjustments = VideoMediaResourceAdjustments(data: adjustmentsData, digest: digest, isStory: false)
                        }
                        resource = LocalFileVideoMediaResource(randomId: Int64.random(in: Int64.min ... Int64.max), path: videoUrl.path, adjustments: resourceAdjustments)
                    }

                    if let previewImage = previewImage {
                        let tempFile = EngineTempBox.shared.tempFile(fileName: "file")
                        defer {
                            EngineTempBox.shared.dispose(tempFile)
                        }
                        if let data = compressImageToJPEG(previewImage, quality: 0.7, tempFilePath: tempFile.path) {
                            context.engine.resources.storeCachedRepresentation(resource: EngineMediaResource(resource), representation: CachedVideoFirstFrameRepresentation(), data: data)
                        }
                    }

                    let media = TelegramMediaFile(fileId: EngineMedia.Id(namespace: Namespaces.Media.LocalFile, id: Int64.random(in: Int64.min ... Int64.max)), partialReference: nil, resource: resource, previewRepresentations: previewRepresentations, videoThumbnails: [], immediateThumbnailData: nil, mimeType: "video/mp4", size: nil, attributes: [.FileName(fileName: "video.mp4"), .Video(duration: finalDuration, size: PixelDimensions(finalDimensions), flags: [.instantRoundVideo], preloadSize: nil, coverTime: nil, videoCodec: nil)], alternativeRepresentations: [])
                    var message: EnqueueMessage = .message(text: "", attributes: [], inlineStickers: [:], mediaReference: .standalone(media: media), threadId: nil, replyToMessageId: nil, replyToStoryId: nil, localGroupingKey: nil, correlationId: nil, bubbleUpEmojiOrStickersets: [])

                    let scheduleTime: Int32? = scheduleTimestamp > 0 ? scheduleTimestamp : nil

                    message = message.withUpdatedAttributes { attributes in
                        var attributes = attributes
                        for i in (0 ..< attributes.count).reversed() {
                            if attributes[i] is NotificationInfoMessageAttribute {
                                attributes.remove(at: i)
                            } else if let _ = scheduleTime, attributes[i] is OutgoingScheduleInfoMessageAttribute {
                                attributes.remove(at: i)
                            }
                        }
                        if isSilent {
                            attributes.append(NotificationInfoMessageAttribute(flags: .muted))
                        }
                        if let scheduleTime = scheduleTime {
                            attributes.append(OutgoingScheduleInfoMessageAttribute(scheduleTime: scheduleTime, repeatPeriod: nil))
                        }
                        return attributes
                    }

                    send(legacyController, message)
                }

                let liveUpload = liveUploadData as? LegacyLiveUploadInterfaceResult
                if liveUpload == nil || adjustments != nil {
                    finish(nil)
                    return
                }
                guard let expectedBytes = Int64(exactly: fileSize) else {
                    send(legacyController, nil)
                    return
                }
                let file = LocalFileMediaResource(fileId: liveUpload?.id ?? Int64.random(in: Int64.min ... Int64.max))
                legacyController.recordingStorage = context.engine.resources.storeRecordedVideo(
                    id: EngineMediaResource.Id(file.id), path: videoUrl.path, expectedBytes: expectedBytes, maxBytes: CameraRoundVideoProfile.maxBytes
                ) { [weak legacyController] result in
                    guard let legacyController else { return }
                    legacyController.finishRecordingDelivery {
                        switch result {
                        case .stored:
                            finish(file)
                        case .requiresConversion:
                            finish(nil)
                        case .failed:
                            send(legacyController, nil)
                        }
                    }
                }
            }
            controller.didDismiss = { [weak legacyController] in
                if let legacyController = legacyController {
                    legacyController.dismiss()
                }
            }
            controller.displaySlowmodeTooltip = { [weak legacyController, weak controller] in
                if let legacyController = legacyController, let controller = controller {
                    let rect = controller.frameForSendButton()
                    displaySlowmodeTooltip(legacyController.displayNode.view, rect)
                }
            }
            legacyController.bindCaptureController(controller)
            
            let presentationDisposable = context.sharedContext.presentationData.start(next: { [weak controller] presentationData in
                if let controller = controller {
                    controller.pallete = legacyInputMicPalette(from: presentationData.theme)
                }
            })
            legacyController.disposables.add(presentationDisposable)
        }
    }
    return legacyController
}
