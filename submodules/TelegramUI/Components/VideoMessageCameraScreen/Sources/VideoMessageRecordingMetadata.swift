import AVFoundation
import Foundation
import SwiftSignalKit

// Keep the recorder's value and completion in order while AVFoundation reads the local file.
let videoMessageRecordingQueue = Queue(name: "VideoMessageCamera.Finalize")

struct VideoMessageRecordingMetadata {
    let side: Int32
    let duration: Double
    let fileSize: Int64

    init?(path: String) {
        let url = URL(fileURLWithPath: path)
        guard let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, fileSize > 0 else {
            return nil
        }
        let asset = AVURLAsset(url: url)
        guard asset.isPlayable, let track = asset.tracks(withMediaType: .video).first,
              track.isEnabled, track.isPlayable else {
            return nil
        }
        // The last camera timestamp excludes the final frame and sometimes the end of the audio.
        // Use the same timeline as the preview and the editor, including across pauses.
        self.init(dimensions: track.naturalSize, videoDuration: track.timeRange.duration.seconds,
                  duration: asset.duration.seconds, fileSize: Int64(fileSize))
    }

    init?(dimensions: CGSize, videoDuration: Double, duration: Double, fileSize: Int64) {
        guard dimensions.width == dimensions.height, let side = Int32(exactly: dimensions.width), side > 0,
              videoDuration.isFinite, videoDuration > 0.0, duration.isFinite, duration > 0.0, fileSize > 0 else {
            return nil
        }
        self.side = side
        self.duration = duration
        self.fileSize = fileSize
    }
}
