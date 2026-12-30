import Camera

struct CameraAudioEncoding: Equatable {
    let format: CameraAudioWriterFormat?
    let bitRate: Int

    var description: String {
        return "AAC \(self.format?.logDescription ?? "the encoder's choice"), \(self.bitRate) bps"
    }

    // Only after unsupported output settings at startup, before appending any sample.
    func startupRetries(hasBluetoothHFPInput: Bool) -> [CameraAudioEncoding] {
        guard hasBluetoothHFPInput else { return [] }
        let rate = (self.format ?? .fallback).sampleRate
        let mono = CameraAudioWriterFormat(sampleRate: rate, channelCount: 1, isInputFormat: false)
        return [
            CameraAudioEncoding(format: mono, bitRate: 32_000),
            CameraAudioEncoding(format: .fallback, bitRate: 64_000)
        ].filter { $0 != self }
    }
}
