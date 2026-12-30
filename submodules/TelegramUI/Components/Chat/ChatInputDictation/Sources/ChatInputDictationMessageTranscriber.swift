import Foundation
import UIKit
import AccountContext
import ChatInputDictationEngine

/// A message-style on-device transcriber: a message's route (someone else's speech: no candidates,
/// `MessageTranscriber.routing`), the server's packs and the models library's downloads, as voice and video messages are
/// transcribed (`LocalMessageTranscription`). Story captions use the same one, so both pick the same language and pack.
/// Main queue.
public extension ChatInputDictationModels {
    static func makeMessageTranscriber(context: AccountContext, log: @escaping (String) -> Void) -> MessageTranscriber {
        // tinylid runs on every one: the list once an hour at most, so a newer tinylid is seen (the guide's §2.3).
        ChatInputDictationModels.languageIdentifierWillRun()
        // The server's list as it is now (one job keeps it); each step's models come from the library, downloaded when
        // they aren't on the device, blocking the transcriber's queue (the library answers on the main queue).
        let catalog = ChatInputDictationModels.catalog
        let library = ChatInputDictationModels.library
        // Someone else's speech: no candidates, never the keyboard's (the guide of 2026-11-24, §8.3;
        // `MessageTranscriber.routing`); downloaded is a file serving the pack (its own or an older one of its line).
        let packRecords = DictationDeviceCapability.supportsTinyASR ? catalog.packs : []
        let routing = MessageTranscriber.routing(packs: packRecords.compactMap(\.pack), downloaded: Set(packRecords.filter { library.localURL(for: $0) != nil }.compactMap(\.pack)), qualities: catalog.packQualities, fileLanguages: library.fileLanguages(of: packRecords))
        // Where a pack writes one language several ways (Uzbek's scripts, Arabic's dialects): the variant picked in
        // Dictation's settings, else the model's default (the guide of 2026-11-24, §3.2).
        var configuration = MessageTranscriber.Configuration()
        configuration.preferredCodes = ChatInputDictationModels.speechSettings.variants
        return MessageTranscriber(store: ChatInputDictationModels.store, routing: {
            return routing
        }, prepare: { need, progress, completion in
            let records: [SpeechModelRecord]
            switch need {
            case .languageIdentifier:
                guard let languageIdentifier = catalog.languageIdentifier else {
                    completion(false)
                    return {}
                }
                records = [languageIdentifier]
            case let .recognizer(pack):
                guard let record = catalog.packs.first(where: { $0.pack == pack }), let voiceActivity = catalog.voiceActivity else {
                    completion(false)
                    return {}
                }
                records = [record, voiceActivity]
            }
            let request = library.ensure(records, progress: progress, completion: completion)
            // Detach only this waiter. The download remains useful to the
            // next dictation or message.
            return { request.release() }
        }, configuration: configuration, log: log)
    }
}
