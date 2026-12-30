import Foundation

/// One square writer profile per recording, including paused segments and
/// a switch between cameras.
public enum CameraRoundVideoProfile: Int {
    case legacy = 400
    case standard = 480

    public var side: Int { self.rawValue }

    /// Leave room for audio and the container within 16 MiB at 60 seconds.
    public var videoBitRate: Int {
        switch self {
        case .legacy: return 1_000_000
        case .standard: return 1_200_000
        }
    }

    public static let maxBytes = 16 * 1024 * 1024

    public static func fitsUploadBudget(path: String) -> Bool {
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return false }
        return size > 0 && size <= Self.maxBytes
    }
}
