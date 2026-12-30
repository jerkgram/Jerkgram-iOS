import Foundation
import UniversalMediaPlayer
import AVFoundation
import SwiftSignalKit

public func convertOpusToAAC(sourcePath: String, allocateTempFile: @escaping () -> String) -> Signal<String?, NoError> {
    return convertOpusToAAC(sourcePath: sourcePath, allocateOutput: {
        let path = allocateTempFile()
        return (path, path)
    })
}

public func convertOpusToAAC<Output>(sourcePath: String, allocateOutput: @escaping () -> (path: String, owner: Output)) -> Signal<Output?, NoError> {
    return convertOpusToAAC(sourcePath: sourcePath, maximumDuration: nil, allocateOutput: allocateOutput)
    |> `catch` { _ -> Signal<Output?, NoError> in .single(nil) }
}

public enum OpusConversionError: Error {
    case tooLong
}

// SoftwareAudioSource(path:) outputs mono PCM at 48 kHz regardless of
// the input rate. Count those frames, never duration metadata or AAC padding.
struct OpusFrameBudget {
    static let sampleRate = 48000
    private var remaining: Int

    init?(maximumDuration: Double?) {
        if let maximumDuration {
            guard maximumDuration >= 0, let frames = Int(exactly: (maximumDuration * Double(Self.sampleRate)).rounded(.down)) else { return nil }
            self.remaining = frames
        } else {
            self.remaining = Int.max
        }
    }

    mutating func consume(_ count: Int) -> Bool {
        guard count > 0, count <= self.remaining else { return false }
        self.remaining -= count
        return true
    }
}

/// Keep the caller's file owner alive through AVAssetWriter's asynchronous
/// finish. Subscribers receive it only after the writer commits the file.
public func convertOpusToAAC<Output>(sourcePath: String, maximumDuration: Double?, allocateOutput: @escaping () -> (path: String, owner: Output)) -> Signal<Output?, OpusConversionError> {
    return Signal { subscriber in
        let queue = Queue()
        let cancelled = Atomic(value: false)
        // Written and read only on the existing conversion queue.
        var cancelWriter: (() -> Void)?
        queue.async {
            guard !cancelled.with({ $0 }) else { return }
            let audioSource = SoftwareAudioSource(path: sourcePath)
            // Header I/O and the caller's allocator can outlive a disposed
            // request. The queued writer cancellation cannot run during either.
            guard !cancelled.with({ $0 }) else { return }
            guard audioSource.hasStream, var budget = OpusFrameBudget(maximumDuration: maximumDuration) else {
                subscriber.putNext(nil)
                subscriber.putCompletion()
                return
            }
            do {
                let output = allocateOutput()
                guard !cancelled.with({ $0 }) else { return }
                let assetWriter = try AVAssetWriter(outputURL: URL(fileURLWithPath: output.path), fileType: .m4a)

                var channelLayout = AudioChannelLayout()
                memset(&channelLayout, 0, MemoryLayout<AudioChannelLayout>.size)
                channelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
                
                let outputSettings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: OpusFrameBudget.sampleRate,
                    AVEncoderBitRateKey: 32000,
                    AVNumberOfChannelsKey: 1,
                    AVChannelLayoutKey: NSData(bytes: &channelLayout, length: MemoryLayout<AudioChannelLayout>.size)
                ]
                
                let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
                guard assetWriter.canAdd(audioInput) else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()
                    return
                }
                assetWriter.add(audioInput)
                guard !cancelled.with({ $0 }) else { return }
                guard assetWriter.startWriting() else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()
                    return
                }
                if cancelled.with({ $0 }) {
                    if assetWriter.status == .writing { assetWriter.cancelWriting() }
                    return
                }
                assetWriter.startSession(atSourceTime: .zero)

                var writing = true
                var hasSamples = false
                cancelWriter = {
                    guard writing else { return }
                    writing = false
                    if assetWriter.status == .writing { assetWriter.cancelWriting() }
                }
                audioInput.requestMediaDataWhenReady(on: queue.queue, using: {
                    guard writing else { return }
                    if cancelled.with({ $0 }) {
                        cancelWriter?()
                        cancelWriter = nil
                        return
                    }
                    // A failed writer need never become ready for more data.
                    guard assetWriter.status == .writing else {
                        writing = false
                        cancelWriter = nil
                        subscriber.putNext(nil)
                        subscriber.putCompletion()
                        return
                    }
                    guard audioInput.isReadyForMoreMediaData else { return }
                    let sample = audioSource.readSampleBuffer()
                    if cancelled.with({ $0 }) {
                        cancelWriter?()
                        cancelWriter = nil
                        return
                    }
                    if let sample {
                        if maximumDuration != nil {
                            let frames = CMSampleBufferGetNumSamples(sample)
                            guard budget.consume(frames) else {
                                cancelWriter?()
                                cancelWriter = nil
                                if frames > 0 {
                                    subscriber.putError(.tooLong)
                                } else {
                                    subscriber.putNext(nil)
                                    subscriber.putCompletion()
                                }
                                return
                            }
                        }
                        if audioInput.append(sample) {
                            hasSamples = true
                            return
                        }
                    } else if hasSamples {
                        writing = false
                        cancelWriter = nil
                        audioInput.markAsFinished()
                        assetWriter.finishWriting {
                            guard !cancelled.with({ $0 }) else { return }
                            subscriber.putNext(assetWriter.status == .completed ? output.owner : nil)
                            subscriber.putCompletion()
                        }
                        return
                    }
                    cancelWriter?()
                    cancelWriter = nil
                    subscriber.putNext(nil)
                    subscriber.putCompletion()
                })
            } catch {
                subscriber.putNext(nil)
                subscriber.putCompletion()
            }
        }

        return ActionDisposable {
            _ = cancelled.swap(true)
            queue.async {
                cancelWriter?()
                cancelWriter = nil
            }
        }
    }
}
