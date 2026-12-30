import Foundation
import TelegramCore

/// The same device mark for tinyasr and Apple Speech, cleared only when
/// a replacement is committed or on explicit local removal.
public typealias LocalTranscriptionMark = LocalAudioTranscriptionMetadata.LocalTranscriptionMark

/// How a transcription made one way meets the switch saying another (the guide of 2026-11-24, §8.3).
public enum LocalTranscriptionWay {
    /// Whether opening a finished transcription transcribes it anew, the other way than it was made:
    /// - made on the device, and the switch now says the server (`switchSaysDevice` false: off, and no secret chat), where
    ///   Premium, a trial or a boost allows it (`serverAllowed`, asked only then: asking shows Premium's tooltip when it
    ///   doesn't, the review of phase 4). The device's path off for another reason (the killswitch, the `speech_to_text`
    ///   gate, models no longer listed) keeps the device's text and asks nothing (the re-review: a free user saw
    ///   Premium's offer at every open);
    /// - made by the server, and the device's path runs now (`deviceRuns`: the switch or a secret chat, and all it
    ///   needs), for a message within the limit (`fitsOnDevice`), unless a remake on the device failed for it before
    ///   (`failedOnDeviceBefore`: this launch; it ran silently at every open and never settled).
    /// None yet, pending or failed transcribe anew as before (the bubbles).
    public static func remakes(madeOnDevice: Bool, switchSaysDevice: Bool, deviceRuns: Bool, fitsOnDevice: Bool, failedOnDeviceBefore: Bool, serverAllowed: @autoclosure () -> Bool) -> Bool {
        if madeOnDevice {
            return !switchSaysDevice && serverAllowed()
        } else {
            return deviceRuns && fitsOnDevice && !failedOnDeviceBefore
        }
    }

    /// Whether the device's failure replaces what the message shows: not a finished transcription made the other way (a
    /// remake that failed would have put the device's reason over the server's text, which then cost a trial to get
    /// back: the review of phase 4).
    public static func failureReplaces(hasFinishedText: Bool, madeOnDevice: Bool) -> Bool {
        return !hasFinishedText || madeOnDevice
    }

    /// Whether a message can be transcribed: one in the cloud, or any of a secret chat's (they never are in the cloud:
    /// incoming ones are `SecretIncoming`, sent ones stay `Local`; the round video's Transcribe did nothing there).
    public static func isTranscribable(messageNamespace: Int32, isSecretChat: Bool) -> Bool {
        return messageNamespace == Namespaces.Message.Cloud || isSecretChat
    }
}
