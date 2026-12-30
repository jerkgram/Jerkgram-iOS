import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

public enum EngineAudioTranscriptionResult {
    /// A readable final was confirmed by a separate storage read.
    case success
    case pending
    case error
}

/// One terminal write per recognizer run. Progress stays with the job, so
/// neither cancellation nor process exit needs a compensating transaction.
public final class LocalAudioTranscriptionWriter {
    private let postbox: Postbox
    private let messageId: MessageId
    private let stableId: UInt32
    private let original: AudioTranscriptionMessageAttribute?
    private var finished = false

    init(postbox: Postbox, messageId: MessageId, stableId: UInt32, original: AudioTranscriptionMessageAttribute?) {
        self.postbox = postbox
        self.messageId = messageId
        self.stableId = stableId
        self.original = original
    }

    // Finish scanning before updating the same index. The scratch list
    // never contains more than one peer and one namespace.
    static func clear(transaction: Transaction, peerId: PeerId, namespace: MessageId.Namespace) -> Int {
        var ids: [MessageId] = []
        transaction.scanMessageAttributes(peerId: peerId, namespace: namespace, tag: .voiceOrInstantVideo, limit: Int.max, { id, attributes in
            if LocalAudioTranscriptionMetadata.isMadeOnDevice(attributes) { ids.append(id) }
            return true
        })
        return self.clear(transaction: transaction, ids: ids).count
    }

    static func clear(transaction: Transaction, ids: [MessageId]) -> [MessageId] {
        var changed: [MessageId] = []
        for id in ids {
            transaction.updateMessage(id, update: { current in
                var attributes = current.attributes
                guard LocalAudioTranscriptionMetadata.removeFromDevice(&attributes) else { return .skip }
                changed.append(id)
                return .update(StoreMessage(updating: current, attributes: attributes, tags: current.tags))
            })
        }
        return changed
    }

    public func store(text: String, error: AudioTranscriptionMessageAttribute.TranscriptionError?, wordTimings: CodableEntry? = nil, failure: CodableEntry? = nil) {
        let _ = self.postbox.transaction { transaction -> Void in
            guard !self.finished, let mark = LocalAudioTranscriptionMetadata.deviceMark else { return }
            self.finished = true
            transaction.updateMessage(self.messageId, update: { currentMessage in
                // Deletion followed by reinsertion can reuse the same MessageId
                // with the same (often empty) transcript but a different owner.
                guard currentMessage.stableId == self.stableId else { return .skip }
                var attributes = currentMessage.attributes
                if let first = attributes.firstIndex(where: { $0 is AudioTranscriptionMessageAttribute }),
                   attributes[(first + 1)...].contains(where: { $0 is AudioTranscriptionMessageAttribute }) {
                    return .skip
                }
                // The device mark can change independently of the audio
                // attribute. Recheck it inside the same transaction before
                // replacing a fragment persisted by an earlier client.
                if let original = self.original, original.id == 0, original.isPending,
                   !LocalAudioTranscriptionMetadata.isMadeOnDevice(attributes) {
                    return .skip
                }
                let incoming = AudioTranscriptionMessageAttribute(id: 0, text: text, isPending: false, didRate: false, error: error)
                let metadata = LocalAudioTranscriptionMetadata(mark: mark, wordTimings: wordTimings, failure: failure)
                guard incoming.applyLocalSnapshot(to: &attributes, metadata: metadata, replacing: self.original) else { return .skip }
                return .update(StoreMessage(updating: currentMessage, attributes: attributes, tags: currentMessage.tags))
            })
        }.startStandalone()
    }
}

/// Only while a second RPC is outstanding. Neither a push for an unknown
/// job nor a request that has been superseded may authorize a replacement.
/// The index holds one entry per live retry, never a postbox or a message.
final class AudioTranscriptionRetry {
    private struct Key: Hashable {
        let account: ObjectIdentifier
        let message: MessageId
    }
    private static let lock = NSLock()
    private static var requests: [Key: AudioTranscriptionRetry] = [:]
    private let key: Key
    private let stableId: UInt32
    private let original: AudioTranscriptionMessageAttribute
    private var candidate: AudioTranscriptionMessageAttribute?
    private var conflict = false

    init?(postbox: Postbox, messageId: MessageId, stableId: UInt32, original: AudioTranscriptionMessageAttribute?) {
        guard let original, original.hasWaitingRemake else { return nil }
        self.key = Key(account: ObjectIdentifier(postbox), message: messageId)
        self.stableId = stableId
        self.original = original
        Self.lock.lock()
        defer { Self.lock.unlock() }
        Self.requests.updateValue(self, forKey: self.key)?.candidate = nil
    }

    func cancel() {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if Self.requests[self.key] === self { Self.requests.removeValue(forKey: self.key) }
        self.candidate = nil
    }

    static func observe(_ push: AudioTranscriptionMessageAttribute, postbox: Postbox, messageId: MessageId,
                        stableId: UInt32, stored: AudioTranscriptionMessageAttribute) {
        let key = Key(account: ObjectIdentifier(postbox), message: messageId)
        Self.lock.lock()
        let request = Self.requests[key]
        Self.lock.unlock()
        guard let request, request.stableId == stableId, stored.acceptsCandidate(push, original: request.original) else { return }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard Self.requests[key] === request, !request.conflict else { return }
        if let candidate = request.candidate, candidate != push {
            // There is no sequence number for choosing between conflicting finals.
            request.candidate = nil
            request.conflict = true
        } else {
            request.candidate = push
        }
    }

    // Take ownership once, on the transaction that applies the RPC. The
    // normal reducer rechecks the complete original revision before writing.
    func resolve(_ reply: AudioTranscriptionMessageAttribute, postbox: Postbox, messageId: MessageId,
                 stableId: UInt32) -> AudioTranscriptionMessageAttribute? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard Self.requests[self.key] === self else { return nil }
        Self.requests.removeValue(forKey: self.key)
        defer { self.candidate = nil }
        guard self.key == Key(account: ObjectIdentifier(postbox), message: messageId),
              self.stableId == stableId, !self.conflict else { return nil }
        if let candidate = self.candidate, reply.error == nil, reply.id == candidate.id {
            if reply.isPending { return candidate }
            if reply.text != candidate.text { return nil }
        }
        return reply
    }
}

// A push has no request snapshot. Keep that distinction explicit and
// apply replies, updates and ratings to the current transaction's owner.
enum AudioTranscriptionUpdate {
    case reply(AudioTranscriptionMessageAttribute, replacing: AudioTranscriptionMessageAttribute?)
    case push(AudioTranscriptionMessageAttribute)
    case rate(Int64)

    static func applyResponse(_ updatedAttribute: AudioTranscriptionMessageAttribute,
                              replacing original: AudioTranscriptionMessageAttribute?, retry: AudioTranscriptionRetry?,
                              postbox: Postbox, transaction: Transaction, messageId: MessageId,
                              stableId: UInt32) -> AudioTranscriptionMessageAttribute? {
        guard let current = transaction.getMessage(messageId), current.stableId == stableId else { return nil }
        let response: AudioTranscriptionMessageAttribute
        if let retry {
            guard let resolved = retry.resolve(updatedAttribute, postbox: postbox, messageId: messageId,
                                              stableId: current.stableId) else { return nil }
            response = resolved
        } else {
            response = updatedAttribute
        }
        guard AudioTranscriptionUpdate.reply(response, replacing: original).apply(transaction: transaction, messageId: messageId),
              response.error == nil else { return nil }
        return response
    }

    @discardableResult
    func apply(transaction: Transaction, messageId: MessageId, pushSource: Postbox? = nil) -> Bool {
        var changed = false
        transaction.updateMessage(messageId, update: { current in
            var attributes = current.attributes
            if let first = attributes.firstIndex(where: { $0 is AudioTranscriptionMessageAttribute }),
               attributes[(first + 1)...].contains(where: { $0 is AudioTranscriptionMessageAttribute }) {
                return .skip
            }
            switch self {
            case let .reply(attribute, original):
                changed = attribute.applyServerReply(to: &attributes, replacing: original)
            case let .push(attribute):
                changed = attribute.applyServerSnapshot(to: &attributes)
                if !changed, let pushSource,
                   let stored = attributes.first(where: { $0 is AudioTranscriptionMessageAttribute }) as? AudioTranscriptionMessageAttribute {
                    AudioTranscriptionRetry.observe(attribute, postbox: pushSource, messageId: messageId,
                                                    stableId: current.stableId, stored: stored)
                }
            case let .rate(id):
                // The context menu can outlive the displayed result.
                guard id != 0, let index = attributes.firstIndex(where: { $0 is AudioTranscriptionMessageAttribute }),
                      let visible = attributes[index] as? AudioTranscriptionMessageAttribute,
                      visible.id == id, !visible.didRate else { return .skip }
                attributes[index] = visible.withDidRate()
                changed = true
            }
            guard changed else { return .skip }
            return .update(StoreMessage(updating: current, attributes: attributes, tags: current.tags))
        })
        return changed
    }
}

private enum InternalAudioTranscriptionResult {
    case success(Api.messages.TranscribedAudio)
    case error(AudioTranscriptionMessageAttribute.TranscriptionError)
    case limitExceeded(Int32)
}

extension AudioTranscriptionRetry {
    static func request(postbox: Postbox, messageId: MessageId, stableId: UInt32, original: AudioTranscriptionMessageAttribute?,
                        _ start: @escaping (AudioTranscriptionRetry?) -> Signal<EngineAudioTranscriptionResult, NoError>) -> Signal<EngineAudioTranscriptionResult, NoError> {
        // mapToSignal can discard the returned signal before subscribing.
        // Register only on start, before the transport can deliver a push.
        return deferred {
            guard let retry = AudioTranscriptionRetry(postbox: postbox, messageId: messageId, stableId: stableId, original: original) else {
                return start(nil)
            }
            return start(retry)
            |> afterDisposed { retry.cancel() }
        }
    }
}

func _internal_transcribeAudio(postbox: Postbox, network: Network, messageId: MessageId) -> Signal<EngineAudioTranscriptionResult, NoError> {
    return postbox.transaction { transaction -> (Api.InputPeer, UInt32, AudioTranscriptionMessageAttribute?)? in
        guard let message = transaction.getMessage(messageId),
              let input = transaction.getPeer(messageId.peerId).flatMap(apiInputPeer) else { return nil }
        let original = message.attributes.first(where: { $0 is AudioTranscriptionMessageAttribute }) as? AudioTranscriptionMessageAttribute
        return (input, message.stableId, original)
    }
    |> mapToSignal { parameters -> Signal<EngineAudioTranscriptionResult, NoError> in
        guard let (inputPeer, stableId, original) = parameters else { return .single(.error) }
        return AudioTranscriptionRetry.request(postbox: postbox, messageId: messageId, stableId: stableId, original: original) { retry in
            return network.request(Api.functions.messages.transcribeAudio(peer: inputPeer, msgId: messageId.id))
            |> map { result -> InternalAudioTranscriptionResult in
                return .success(result)
            }
            |> `catch` { error -> Signal<InternalAudioTranscriptionResult, NoError> in
                let mappedError: AudioTranscriptionMessageAttribute.TranscriptionError
                if error.errorDescription.hasPrefix("FLOOD_WAIT_") {
                    if let range = error.errorDescription.range(of: "_", options: .backwards) {
                        if let value = Int32(error.errorDescription[range.upperBound...]) {
                            return .single(.limitExceeded(value))
                        }
                    }
                    mappedError = .generic
                } else if error.errorDescription == "MSG_VOICE_TOO_LONG" {
                    mappedError = .tooLong
                } else {
                    mappedError = .generic
                }
                return .single(.error(mappedError))
            }
            |> mapToSignal { result -> Signal<EngineAudioTranscriptionResult, NoError> in
                return postbox.transaction { transaction -> AudioTranscriptionMessageAttribute? in
                    let updatedAttribute: AudioTranscriptionMessageAttribute
                    switch result {
                    case let .success(transcribedAudio):
                        switch transcribedAudio {
                        case let .transcribedAudio(transcribedAudioData):
                            let (flags, transcriptionId, text, trialRemainingCount, trialUntilDate) = (transcribedAudioData.flags, transcribedAudioData.transcriptionId, transcribedAudioData.text, transcribedAudioData.trialRemainsNum, transcribedAudioData.trialRemainsUntilDate)
                            let isPending = (flags & (1 << 0)) != 0
                            updatedAttribute = AudioTranscriptionMessageAttribute(id: transcriptionId, text: text, isPending: isPending, didRate: false, error: nil)

                            _internal_updateAudioTranscriptionTrialState(transaction: transaction) { current in
                                var updated = current
                                if let trialRemainingCount = trialRemainingCount, trialRemainingCount > 0 {
                                    updated = updated.withUpdatedRemainingCount(trialRemainingCount)
                                } else if let trialUntilDate = trialUntilDate {
                                    updated = updated.withUpdatedCooldownUntilTime(trialUntilDate)
                                } else {
                                    updated = updated.withUpdatedCooldownUntilTime(nil)
                                }
                                return updated
                            }
                        }
                    case let .error(error):
                        updatedAttribute = AudioTranscriptionMessageAttribute(id: 0, text: "", isPending: false, didRate: false, error: error)
                    case let .limitExceeded(timeout):
                        let cooldownTime = Int32(CFAbsoluteTimeGetCurrent() + NSTimeIntervalSince1970) + timeout
                        _internal_updateAudioTranscriptionTrialState(transaction: transaction) { current in
                            var updated = current
                            updated = updated.withUpdatedCooldownUntilTime(cooldownTime)
                            return updated
                        }
                        return nil
                    }

                    return AudioTranscriptionUpdate.applyResponse(updatedAttribute, replacing: original, retry: retry,
                        postbox: postbox, transaction: transaction, messageId: messageId, stableId: stableId)
                }
                |> mapToSignal { response -> Signal<EngineAudioTranscriptionResult, NoError> in
                    guard let response, response.id != 0 else { return .single(.error) }
                    if response.isPending { return .single(.pending) }
                    guard response.text.contains(where: { !$0.isWhitespace }) else { return .single(.error) }
                    return postbox.verifyStoredMessageAttributes([messageId], expectedStableId: stableId, matches: { attributes in
                        let results = attributes.compactMap { $0 as? AudioTranscriptionMessageAttribute }
                        guard results.count == 1, let final = results.first else { return false }
                        return final.id == response.id && final.text == response.text && !final.isPending && final.error == nil
                    })
                    |> map { $0 ? .success : .error }
                }
            }
        }
    }
}

func _internal_rateAudioTranscription(postbox: Postbox, network: Network, messageId: MessageId, id: Int64, isGood: Bool) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Api.InputPeer? in
        guard let input = transaction.getPeer(messageId.peerId).flatMap(apiInputPeer),
              AudioTranscriptionUpdate.rate(id).apply(transaction: transaction, messageId: messageId) else {
            return nil
        }
        return input
    }
    |> mapToSignal { inputPeer -> Signal<Never, NoError> in
        guard let inputPeer = inputPeer else {
            return .complete()
        }
        return network.request(Api.functions.messages.rateTranscribedAudio(peer: inputPeer, msgId: messageId.id, transcriptionId: id, good: isGood ? .boolTrue : .boolFalse))
        |> `catch` { _ -> Signal<Api.Bool, NoError> in
            return .single(.boolFalse)
        }
        |> ignoreValues
    }
}

public enum AudioTranscription {
    public struct TrialState: Equatable, Codable {
        public let cooldownUntilTime: Int32?
        public let remainingCount: Int32
        
        func withUpdatedCooldownUntilTime(_ time: Int32?) -> AudioTranscription.TrialState {
            return AudioTranscription.TrialState(cooldownUntilTime: time, remainingCount: time != nil ? 0 : max(1, self.remainingCount))
        }
        
        func withUpdatedRemainingCount(_ remainingCount: Int32) -> AudioTranscription.TrialState {
            return AudioTranscription.TrialState(remainingCount: remainingCount)
        }
        
        public init(cooldownUntilTime: Int32? = nil, remainingCount: Int32) {
            self.cooldownUntilTime = cooldownUntilTime
            self.remainingCount = remainingCount
        }
        
        public static var defaultValue: AudioTranscription.TrialState {
            return AudioTranscription.TrialState(
                cooldownUntilTime: nil,
                remainingCount: 1
            )
        }
    }
}

func _internal_updateAudioTranscriptionTrialState(transaction: Transaction, _ f: (AudioTranscription.TrialState) -> AudioTranscription.TrialState) {
    let current = transaction.getPreferencesEntry(key: PreferencesKeys.audioTranscriptionTrialState)?.get(AudioTranscription.TrialState.self) ?? .defaultValue
    transaction.setPreferencesEntry(key: PreferencesKeys.audioTranscriptionTrialState, value: PreferencesEntry(f(current)))
}
