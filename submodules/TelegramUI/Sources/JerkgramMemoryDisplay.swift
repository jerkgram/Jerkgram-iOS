/// Root-local presentation state. Each new activation starts with an empty value.
struct JerkgramMemoryDisplay {
    private var previousMiB: Int?
    private var previousTime: Double?

    mutating func update(bytes: Int, time: Double) -> String? {
        // Allow a little jitter in the existing half-second app timer.
        if let previousTime = self.previousTime, time - previousTime < 0.95 {
            return nil
        }
        self.previousTime = time
        let mib = bytes > 0 ? bytes / 1_048_576 + (bytes % 1_048_576 >= 524_288 ? 1 : 0) : -1
        guard self.previousMiB != mib else { return nil }
        self.previousMiB = mib
        return mib < 0 ? "RAM —" : "RAM \(mib) MiB"
    }
}
