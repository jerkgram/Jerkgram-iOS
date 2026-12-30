import Foundation

public enum JerkgramDownloadBoostMode: String, CaseIterable {
    case off
    case medium
    case maximum
}

enum JerkgramDownloadBoostPolicy {
    struct Parameters {
        let mode: JerkgramDownloadBoostMode
        let partSize: Int64
        let maxPendingParts: Int
        let initialWindow: Int
        let adaptiveLargePartSize: Int64
    }

    static func parameters(mode: JerkgramDownloadBoostMode, size: Int64?, isStory: Bool, fastDownloads: Bool, encrypted: Bool, isCdn: Bool = false) -> Parameters {
        let stockPart: Int64 = isCdn ? 128 * 1024 : (isStory ? 512 * 1024 : 128 * 1024)
        let stockPending = fastDownloads ? (isCdn ? 32 : 16) : 6
        // Small, unknown-size, encrypted and CDN paths retain the exact stock policy.
        guard !isCdn, !encrypted, let size, size > 1024 * 1024, mode != .off else {
            return Parameters(mode: .off, partSize: stockPart, maxPendingParts: stockPending, initialWindow: 6, adaptiveLargePartSize: 512 * 1024)
        }
        switch mode {
        case .off:
            return Parameters(mode: .off, partSize: stockPart, maxPendingParts: stockPending, initialWindow: 6, adaptiveLargePartSize: 512 * 1024)
        case .medium:
            return Parameters(mode: mode, partSize: 512 * 1024, maxPendingParts: max(stockPending, 8), initialWindow: fastDownloads ? 8 : 6, adaptiveLargePartSize: 512 * 1024)
        case .maximum:
            return Parameters(mode: mode, partSize: 1024 * 1024, maxPendingParts: max(stockPending, 12), initialWindow: fastDownloads ? 12 : 6, adaptiveLargePartSize: 1024 * 1024)
        }
    }
}
