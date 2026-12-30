import Foundation

/// A fixed-size aggregate. No frame history, route names or operation payloads.
struct JerkgramPerformanceStatistics: Equatable {
    static let limit: Double = 600
    private var previousCPU: Double?
    private var previousCPUTime: Double?
    private var lastSampleTime: Double?
    private var previousFrame: Double?
    private var measuredCPU = 0.0
    private var measuredTime = 0.0
    private(set) var powerSamples = 0
    private(set) var lowPowerSamples = 0
    var averageCPUPercent: Double? {
        guard self.measuredTime > 0 else { return nil }
        return self.measuredCPU * 100.0 / self.measuredTime
    }
    private(set) var maxCPUPercent: Double?
    private(set) var peakRSSBytes: Int64?
    private(set) var maxWait: Double?
    private(set) var maxFrameInterval: Double?
    private(set) var intervals = 0

    mutating func recordSample(time: Double, cpuSeconds: Double?, peakRSS: Int64?, delivered: Double, lowPower: Bool? = nil) {
        guard time.isFinite, delivered.isFinite, delivered >= time else { return }
        if let lastSampleTime, time <= lastSampleTime { return }
        // A failed getrusage still delivers a power-state and queue-latency
        // sample. Only successful CPU reads advance the CPU interval.
        self.lastSampleTime = time
        if let lowPower {
            self.powerSamples += 1
            if lowPower { self.lowPowerSamples += 1 }
        }
        if let cpuSeconds, cpuSeconds.isFinite, cpuSeconds >= 0 {
            if let previousCPU, let previousCPUTime, cpuSeconds >= previousCPU {
                let percent = (cpuSeconds - previousCPU) * 100.0 / (time - previousCPUTime)
                if percent.isFinite {
                    self.measuredCPU += cpuSeconds - previousCPU
                    self.measuredTime += time - previousCPUTime
                    self.maxCPUPercent = max(self.maxCPUPercent ?? 0, percent)
                }
            }
            self.previousCPU = cpuSeconds
            self.previousCPUTime = time
        }
        if let peakRSS, peakRSS > 0 {
            self.peakRSSBytes = max(self.peakRSSBytes ?? 0, peakRSS)
        }
        self.maxWait = max(self.maxWait ?? 0, delivered - time)
    }

    mutating func recordFrame(_ timestamp: Double) {
        guard timestamp.isFinite else { return }
        if let previousFrame {
            guard timestamp > previousFrame else { return }
            self.maxFrameInterval = max(self.maxFrameInterval ?? 0, timestamp - previousFrame)
            self.intervals += 1
        }
        self.previousFrame = timestamp
    }
}
