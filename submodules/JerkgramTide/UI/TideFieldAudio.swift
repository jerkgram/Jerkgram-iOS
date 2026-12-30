import AudioFeatureExtraction
import Foundation
import ProfileMusicAnalysis

/// A fresh receiver per MediaManager subscription. The renderer already
/// computes spectral features. Keep the tempo fit and normalization off
/// both its tap queue and the UI queue. No second decoder or PCM cache.
final class TideFieldAudio: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "Jerkgram.Tide.Beat", qos: .utility, autoreleaseFrequency: .workItem)
    private let analysis = ProfileMusicLiveAnalysis(framesPerSecond: 44100 / Double(AudioFeatureExtractor.hop))
    private let access = NSLock()
    @MainActor private var previous: ProfileMusicPulse?

    // Inbound batches preserve the original boundaries used for fitting.
    // Bound a stalled worker to ~3 seconds of spectral data. A gap in the
    // stream resets the original live analyzer at the next delivered frame.
    private static let limit = 3 * 44100 / AudioFeatureExtractor.hop
    private let inbox = NSLock()
    private var pending: [[AudioFeatureFrame]] = []
    private var count = 0

    var receiver: ([AudioFeatureFrame]) -> Void {
        { [weak self] frames in self?.receive(frames) }
    }

    private func receive(_ frames: [AudioFeatureFrame]) {
        guard !frames.isEmpty else { return }
        inbox.lock()
        let wake = pending.isEmpty
        if frames.count > Self.limit - count {
            pending.removeAll(keepingCapacity: true)
            count = 0
        }
        let packet = frames.count > Self.limit ? Array(frames.suffix(Self.limit)) : frames
        pending.append(packet)
        count += packet.count
        inbox.unlock()
        guard wake else { return }
        Self.worker.async { [weak self] in
            guard let packets = self?.take() else { return }
            for packet in packets {
                guard let self else { return }
                self.append(packet)
            }
        }
    }

    private func take() -> [[AudioFeatureFrame]] {
        inbox.lock()
        defer { inbox.unlock() }
        let packets = pending
        pending = []
        count = 0
        return packets
    }

    private func append(_ packet: [AudioFeatureFrame]) {
        let span = TideProbe.begin("BeatAnalysis")
        defer { TideProbe.end("BeatAnalysis", span) }
        access.lock()
        analysis.append(packet)
        access.unlock()
    }

    @MainActor func sample(at time: Double) -> ProfileMusicPulse? {
        // Never block a display tick behind the once-per-second fit.
        // On contention retain the last pulse for this subscription only.
        guard access.try() else {
            TideProbe.event("BeatBusy")
            return previous
        }
        defer { access.unlock() }
        let span = TideProbe.begin("BeatSample")
        defer { TideProbe.end("BeatSample", span) }
        previous = analysis.sample(at: time)
        return previous
    }
}
