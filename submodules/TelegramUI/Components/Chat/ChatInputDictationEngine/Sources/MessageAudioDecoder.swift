import Foundation
import AVFoundation

/// The reported length is an allocation hint. Only samples actually delivered
/// by the resampler count towards the 20-minute gate.
struct MessageAudioSamples {
    static let sampleRate = 16000
    static let maximumCount = Int(LocalMessageTranscriptionGate.maximumDuration) * sampleRate
    private(set) var values: [Float] = []

    init?(frames: Int64, rate: Double, tail: Int) {
        guard rate.isFinite, rate >= 1, tail >= 0 else { return nil }
        let estimate = Double(max(0, frames)) * Double(Self.sampleRate) / rate
        let capacity = estimate <= Double(Self.maximumCount) ? estimate + Double(tail) : Double(tail)
        self.values.reserveCapacity(Int(min(Double(Self.maximumCount), capacity)))
    }

    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard samples.count <= Self.maximumCount - self.values.count else { return false }
        let required = self.values.count + samples.count
        if required > self.values.capacity {
            self.values.reserveCapacity(min(Self.maximumCount, max(required, self.values.capacity * 2)))
        }
        self.values.append(contentsOf: samples)
        return true
    }
}

/// 16 kHz mono Float32 from voice messages, videos and test clips. Blocking
/// AVAudioFile work belongs to the decode queue.
public enum MessageAudioDecoder {
    public static let sampleRate = MessageAudioSamples.sampleRate

    public enum Outcome {
        case decoded([Float])
        case tooLong
        case cancelled
        case failed
    }

    public static func decode(url: URL) -> [Float]? {
        guard case let .decoded(samples) = decode(url: url, isCancelled: { false }) else { return nil }
        return samples
    }

    public static func decode(url: URL, isCancelled: @escaping () -> Bool) -> Outcome {
        guard !isCancelled() else { return .cancelled }
        guard let file = try? AVAudioFile(forReading: url) else { return .failed }
        let source = file.processingFormat
        guard source.sampleRate.isFinite, source.sampleRate >= 1, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.sampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { return .failed }
        converter.downmix = true
        // One second, at most 1 MiB of Float32 input across all channels.
        let chunk = AVAudioFrameCount(min(source.sampleRate, Double(262144 / source.channelCount)))
        guard chunk > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk) else { return .failed }
        let outputCapacity = AVAudioFrameCount(Double(chunk) * target.sampleRate / source.sampleRate) + 4096
        guard !isCancelled() else { return .cancelled }
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outputCapacity),
              var samples = MessageAudioSamples(frames: file.length, rate: source.sampleRate, tail: Int(outputCapacity)) else { return .failed }
        var ended = false
        var failed = false
        while true {
            guard !isCancelled() else { return .cancelled }
            let position = file.framePosition
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if ended || isCancelled() || file.framePosition >= file.length {
                    ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: chunk)
                } catch {
                    failed = true
                    ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            guard !isCancelled() else { return .cancelled }
            guard status != .error, !failed else { return .failed }
            if output.frameLength > 0 {
                guard let data = output.floatChannelData?[0] else { return .failed }
                guard samples.append(UnsafeBufferPointer(start: data, count: Int(output.frameLength))) else { return .tooLong }
            }
            if status == .endOfStream || (status == .inputRanDry && ended) {
                break
            }
            guard output.frameLength > 0 || file.framePosition > position else { return .failed }
        }
        return samples.values.isEmpty ? .failed : .decoded(samples.values)
    }
}
