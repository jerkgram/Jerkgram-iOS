import XCTest
import Postbox
@testable import TelegramCore

/// `containsSecretMedia` decides whether a message's media is self-destructing, and with it whether
/// the context menu, the gallery and the share sheet offer to save, share or forward it. Opening timed
/// media raises the stored timer to the media's duration, so that the countdown outlasts playback
/// (`mediaTimerTimeoutOnOpening`); a timer raised past a minute must still count as one (#156: a video of
/// over 61 seconds with a 3/10/30 second timer could be saved to Photos once watched).
final class MediaViewTimerTests: XCTestCase {
    private let peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1))
    private let secretChatPeerId = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(2))
    private let date: Int32 = 1_000_000
    private let openedAt: Int32 = 1_000_100
    private let mediaTimers: [Int32] = [3, 10, 30]
    private let videoDurations: [Double] = [30, 58, 62, 5 * 60]
    private let chatAutoDeletePeriod: Int32 = 24 * 60 * 60

    private func video(duration: Double) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 1), partialReference: nil, resource: LocalFileMediaResource(fileId: 1), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "video/mp4", size: nil, attributes: [.Video(duration: duration, size: PixelDimensions(width: 640, height: 360), flags: [], preloadSize: nil, coverTime: nil, videoCodec: nil)], alternativeRepresentations: [])
    }

    private func photo() -> TelegramMediaImage {
        return TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 1), representations: [], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
    }

    private func message(_ attributes: [MessageAttribute], media: [Media], incoming: Bool = true, peerId: PeerId? = nil) -> Message {
        return Message(stableId: 1, stableVersion: 0, id: MessageId(peerId: peerId ?? self.peerId, namespace: Namespaces.Message.Cloud, id: 1), globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: self.date, flags: incoming ? [.Incoming] : [], tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: nil, text: "", attributes: attributes, media: media, peers: SimpleDictionary(), associatedMessages: SimpleDictionary(), associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
    }

    /// What `_internal_markMessageContentAsConsumedInteractively` stores once the recipient opens the media; it must
    /// mirror that function, which raises both kinds of timer through `mediaTimerTimeoutOnOpening`.
    private func opened(_ message: Message) -> Message {
        let attributes: [MessageAttribute] = message.attributes.map { attribute in
            if let attribute = attribute as? AutoclearTimeoutMessageAttribute, attribute.countdownBeginTime == nil {
                return AutoclearTimeoutMessageAttribute(timeout: mediaTimerTimeoutOnOpening(timeout: attribute.timeout, mediaDuration: message.secretMediaDuration), countdownBeginTime: self.openedAt)
            } else if let attribute = attribute as? AutoremoveTimeoutMessageAttribute, attribute.countdownBeginTime == nil {
                return AutoremoveTimeoutMessageAttribute(timeout: mediaTimerTimeoutOnOpening(timeout: attribute.timeout, mediaDuration: message.secretMediaDuration), countdownBeginTime: self.openedAt)
            }
            return attribute
        }
        return message.withUpdatedAttributes(attributes)
    }

    private func isSharedMediaTagged(_ message: Message) -> Bool {
        let (tags, _) = tagsForStoreMessage(incoming: message.flags.contains(.Incoming), attributes: message.attributes, media: message.media, textEntities: nil, isPinned: false)
        return tags.contains(.photoOrVideo) || tags.contains(.photo) || tags.contains(.video)
    }

    func testBurnTargetsOnlyIncomingUnopenedCloudMedia() {
        let owner = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(12))
        let voice = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 2), partialReference: nil, resource: LocalFileMediaResource(fileId: 2), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "audio/ogg", size: nil, attributes: [.Audio(isVoice: true, duration: 5, title: nil, performer: nil, waveform: nil)], alternativeRepresentations: [])
        let round = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 3), partialReference: nil, resource: LocalFileMediaResource(fileId: 3), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "video/mp4", size: nil, attributes: [.Video(duration: 30, size: PixelDimensions(width: 480, height: 480), flags: [.instantRoundVideo], preloadSize: nil, coverTime: nil, videoCodec: nil)], alternativeRepresentations: [])
        let media: [Media] = [self.photo(), self.video(duration: 140), voice, round]
        let unread = ConsumableContentMessageAttribute(consumed: false)
        let read = ConsumableContentMessageAttribute(consumed: true)
        let purge = AutoremoveTimeoutMessageAttribute(timeout: self.chatAutoDeletePeriod, countdownBeginTime: self.date)
        for file in media {
            XCTAssertNil(JerkgramBurnTarget(message: self.message([unread], media: [file]), accountPeerId: owner))
            XCTAssertNil(JerkgramBurnTarget(message: self.message([purge, unread], media: [file]), accountPeerId: owner))
            for timeout in self.mediaTimers + [viewOnceTimeout] {
                let clear = AutoclearTimeoutMessageAttribute(timeout: timeout, countdownBeginTime: nil)
                let row = self.message([purge, clear, unread], media: [file])
                let target = JerkgramBurnTarget(message: row, accountPeerId: owner)
                XCTAssertEqual(target?.isViewOnce, timeout == viewOnceTimeout)
                XCTAssertNotEqual(target, JerkgramBurnTarget(message: row.withUpdatedStableVersion(stableVersion: 2), accountPeerId: owner))
                XCTAssertNil(JerkgramBurnTarget(message: self.opened(row), accountPeerId: owner))
                XCTAssertNil(JerkgramBurnTarget(message: row, accountPeerId: self.peerId))
                XCTAssertNil(JerkgramBurnTarget(message: self.message([clear, unread], media: [file], incoming: false), accountPeerId: owner))
                if timeout == viewOnceTimeout, let recording = file as? TelegramMediaFile, recording.isInstantVideo || recording.isVoice {
                    XCTAssertNotNil(JerkgramBurnTarget(message: self.message([clear, read], media: [file]), accountPeerId: owner))
                    XCTAssertNotNil(JerkgramBurnTarget(message: self.message([clear], media: [file]), accountPeerId: owner))
                    let marker = AutoremoveTimeoutMessageAttribute(timeout: viewOnceTimeout, countdownBeginTime: nil)
                    for flags: [MessageAttribute] in [[], [unread], [read]] {
                        let incoming = self.message([marker] + flags, media: [file])
                        XCTAssertEqual(incoming.minAutoremoveOrClearTimeout, viewOnceTimeout)
                        XCTAssertEqual(JerkgramBurnTarget(message: incoming, accountPeerId: owner)?.isViewOnce, true)
                        XCTAssertNil(JerkgramBurnTarget(message: self.opened(incoming), accountPeerId: owner))
                        XCTAssertNil(JerkgramBurnTarget(message: self.message([marker] + flags, media: [file], incoming: false), accountPeerId: owner))
                    }
                    XCTAssertNil(JerkgramBurnTarget(message: self.message([clear, marker, unread], media: [file]), accountPeerId: owner))
                    XCTAssertNil(JerkgramBurnTarget(message: self.message([marker, marker, unread], media: [file]), accountPeerId: owner))
                    let ack = ConsumableContentMessageAttribute(consumed: true, playbackAcknowledged: true)
                    let encoder = PostboxEncoder()
                    ack.encode(encoder)
                    let persisted = ConsumableContentMessageAttribute(decoder: PostboxDecoder(buffer: encoder.makeReadBufferAndReset()))
                    XCTAssertNil(JerkgramBurnTarget(message: self.message([clear, persisted], media: [file]), accountPeerId: owner))
                    XCTAssertNil(JerkgramBurnTarget(message: self.message([marker, persisted], media: [file]), accountPeerId: owner))
                } else {
                    XCTAssertNil(JerkgramBurnTarget(message: self.message([clear, read], media: [file]), accountPeerId: owner))
                }
                XCTAssertNil(JerkgramBurnTarget(message: self.message([clear, unread], media: [TelegramMediaExpiredContent(data: .file)]), accountPeerId: owner))
            }
        }
    }

    func testTimedVideoInCloudChatIsSecretBeforeAndAfterOpeningWhateverItsDuration() {
        for timer in self.mediaTimers {
            for duration in self.videoDurations {
                let received = self.message([AutoclearTimeoutMessageAttribute(timeout: timer, countdownBeginTime: nil)], media: [self.video(duration: duration)])
                XCTAssertTrue(received.containsSecretMedia, "\(duration)s video, \(timer)s timer, unopened")
                XCTAssertFalse(self.isSharedMediaTagged(received), "\(duration)s video, \(timer)s timer, unopened")

                let watched = self.opened(received)
                XCTAssertEqual(watched.autoclearAttribute?.timeout, max(timer, Int32(duration)))
                XCTAssertTrue(watched.containsSecretMedia, "\(duration)s video, \(timer)s timer, watched")
                XCTAssertFalse(self.isSharedMediaTagged(watched), "\(duration)s video, \(timer)s timer, watched")
            }
        }
    }

    func testTimedVideoInCloudChatWithAutoDeleteIsSecretAfterOpening() {
        let received = self.message([
            AutoclearTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil),
            AutoremoveTimeoutMessageAttribute(timeout: self.chatAutoDeletePeriod, countdownBeginTime: self.date)
        ], media: [self.video(duration: 62)])
        XCTAssertTrue(received.containsSecretMedia)
        XCTAssertTrue(self.opened(received).containsSecretMedia)
        XCTAssertFalse(self.isSharedMediaTagged(self.opened(received)))
    }

    func testCloudMediaTimerIsSecretWhateverItsTimeout() {
        let longTimer = self.message([AutoclearTimeoutMessageAttribute(timeout: 2 * 60, countdownBeginTime: nil)], media: [self.video(duration: 30)])
        XCTAssertTrue(longTimer.containsSecretMedia)
        XCTAssertFalse(self.isSharedMediaTagged(longTimer))
        let startedOtherDuration = self.message([AutoclearTimeoutMessageAttribute(timeout: 90, countdownBeginTime: self.openedAt)], media: [self.video(duration: 62)])
        XCTAssertTrue(startedOtherDuration.containsSecretMedia)
    }

    func testStartedTimerWithOutOfRangeDurationIsNotAMediaTimer() {
        for duration in [Double.nan, Double.infinity, 1e12, -1e12] {
            let received = self.message([AutoremoveTimeoutMessageAttribute(timeout: self.chatAutoDeletePeriod, countdownBeginTime: self.date)], media: [self.video(duration: duration)])
            XCTAssertFalse(received.containsSecretMedia, "\(duration)")
        }
    }

    func testTimedVideoWithOutOfRangeDurationStaysSecretAfterOpening() {
        for duration in [Double.nan, Double.infinity, 1e12, -1e12] {
            let received = self.message([AutoremoveTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil)], media: [self.video(duration: duration)], peerId: self.secretChatPeerId)
            let watched = self.opened(received)
            XCTAssertEqual(watched.autoremoveAttribute?.timeout, 10, "\(duration)")
            XCTAssertTrue(watched.containsSecretMedia, "\(duration)")
        }
    }

    func testTimedVideoInSecretChatIsSecretAfterOpening() {
        for timer in self.mediaTimers {
            let received = self.message([AutoremoveTimeoutMessageAttribute(timeout: timer, countdownBeginTime: nil)], media: [self.video(duration: 62)], peerId: self.secretChatPeerId)
            XCTAssertTrue(received.containsSecretMedia)
            XCTAssertTrue(self.opened(received).containsSecretMedia, "\(timer)s timer")
        }
    }

    func testViewOnceVideoIsSecret() {
        let received = self.message([AutoclearTimeoutMessageAttribute(timeout: viewOnceTimeout, countdownBeginTime: nil)], media: [self.video(duration: 62)])
        XCTAssertTrue(received.containsSecretMedia)
        let watched = self.opened(received)
        XCTAssertEqual(watched.autoclearAttribute?.timeout, viewOnceTimeout)
        XCTAssertTrue(watched.containsSecretMedia)
    }

    func testTimedPhotoIsSecret() {
        for timer in self.mediaTimers {
            let received = self.message([AutoclearTimeoutMessageAttribute(timeout: timer, countdownBeginTime: nil)], media: [self.photo()])
            XCTAssertTrue(received.containsSecretMedia)
            XCTAssertTrue(self.opened(received).containsSecretMedia)
            XCTAssertFalse(self.isSharedMediaTagged(self.opened(received)))
        }
    }

    func testOutgoingTimedVideoIsSecret() {
        for duration in self.videoDurations {
            let sent = self.message([AutoclearTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil)], media: [self.video(duration: duration)], incoming: false)
            XCTAssertTrue(sent.containsSecretMedia, "\(duration)s video")
        }
    }

    func testUntimedVideoIsNotSecret() {
        let received = self.message([], media: [self.video(duration: 62)])
        XCTAssertFalse(received.containsSecretMedia)
        XCTAssertTrue(self.isSharedMediaTagged(received))
    }

    func testChatAutoDeletePeriodIsNotAMediaTimer() {
        for duration in self.videoDurations {
            let received = self.message([AutoremoveTimeoutMessageAttribute(timeout: self.chatAutoDeletePeriod, countdownBeginTime: self.date)], media: [self.video(duration: duration)])
            XCTAssertFalse(received.containsSecretMedia, "\(duration)s video")
            XCTAssertTrue(self.isSharedMediaTagged(received), "\(duration)s video")
        }
        let secretChatHourTimer = self.message([AutoremoveTimeoutMessageAttribute(timeout: 60 * 60, countdownBeginTime: nil)], media: [self.video(duration: 62)], peerId: self.secretChatPeerId)
        XCTAssertFalse(secretChatHourTimer.containsSecretMedia)
    }
}
