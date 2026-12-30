import Foundation
import Speech
import SwiftSignalKit

public struct LocallyTranscribedAudio {
    public var text: String
    public var isFinal: Bool
}

/// Speech uses one recognizer for the current locale. The caller owns a
/// completed m4a and its lease remains alive through the last callback.
public func transcribeAudio(path: String, keepingAlive owner: AnyObject) -> Signal<LocallyTranscribedAudio?, NoError> {
    guard #available(iOS 13.0, *) else {
        return .single(nil)
    }
    return Signal { subscriber in
        let disposable = MetaDisposable()
        let cancelled = Atomic(value: false)
        SFSpeechRecognizer.requestAuthorization { status in
            Queue.mainQueue().async {
                guard !cancelled.with({ $0 }) else { return }
                guard status == .authorized, let recognizer = SFSpeechRecognizer(locale: Locale.current),
                      recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()
                    return
                }

                recognizer.defaultTaskHint = .dictation
                let request = SFSpeechURLRecognitionRequest(url: URL(fileURLWithPath: path))
                if #available(iOS 16.0, *) {
                    request.addsPunctuation = true
                }
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = false

                let task = recognizer.recognitionTask(with: request, resultHandler: { result, error in
                    defer { withExtendedLifetime(owner) {} }
                    guard !cancelled.with({ $0 }) else { return }
                    guard let result, result.isFinal || error == nil else {
                        subscriber.putNext(nil)
                        subscriber.putCompletion()
                        return
                    }
                    subscriber.putNext(LocallyTranscribedAudio(text: result.bestTranscription.formattedString, isFinal: result.isFinal))
                    if result.isFinal {
                        subscriber.putCompletion()
                    }
                })
                disposable.set(ActionDisposable {
                    withExtendedLifetime(recognizer) {
                        task.cancel()
                    }
                })
            }
        }
        return ActionDisposable {
            _ = cancelled.swap(true)
            disposable.dispose()
        }
    }
    |> runOn(.mainQueue())
}
