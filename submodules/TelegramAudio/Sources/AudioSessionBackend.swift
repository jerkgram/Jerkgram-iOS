import Foundation
import AVFoundation

// Everything that touches `AVAudioSession` on behalf of the `ManagedAudioSession` implementations.
// The route and output-mode code is shared by both, so they route identically.

func describeAudioPort(_ port: AVAudioSessionPortDescription) -> String {
    return "\(port.portName) [\(port.portType.rawValue)]"
}

/// Everything needed to tell "the app pinned this input" apart from "the system chose this input".
func audioInputStateDescription() -> String {
    let session = AVAudioSession.sharedInstance()
    let preferred = session.preferredInput.map(describeAudioPort) ?? "<none>"
    let current = session.currentRoute.inputs.map(describeAudioPort).joined(separator: ", ")
    let available = (session.availableInputs ?? []).map(describeAudioPort).joined(separator: ", ")
    return "preferredInput=\(preferred) route.inputs=[\(current)] available=[\(available)]"
}

/// The output side of the session: whether a call is still in voiceChat, where its sound goes and the hardware
/// volume (bug #205: a group call too loud on wired headphones at the lowest hardware volume).
public func audioSessionOutputStateDescription(category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions, outputs: [AudioSessionRoutePort], outputVolume: Float) -> String {
    let outputsDescription = outputs.map({ "\($0.name) [\($0.portType.rawValue)]" }).joined(separator: ", ")
    return "category=\(category.rawValue) mode=\(mode.rawValue) options=\(options.rawValue) route.outputs=[\(outputsDescription)] outputVolume=\(String(format: "%.3f", outputVolume))"
}

func audioOutputStateDescription() -> String {
    let session = AVAudioSession.sharedInstance()
    return audioSessionOutputStateDescription(category: session.category, mode: session.mode, options: session.categoryOptions, outputs: session.currentRoute.outputs.map(AudioSessionRoutePort.init), outputVolume: session.outputVolume)
}

public func audioSessionRouteChangeReasonDescription(_ reason: AVAudioSession.RouteChangeReason) -> String {
    switch reason {
    case .unknown:
        return "unknown"
    case .newDeviceAvailable:
        return "newDeviceAvailable"
    case .oldDeviceUnavailable:
        return "oldDeviceUnavailable"
    case .categoryChange:
        return "categoryChange"
    case .override:
        return "override"
    case .wakeFromSleep:
        return "wakeFromSleep"
    case .noSuitableRouteForCategory:
        return "noSuitableRouteForCategory"
    case .routeConfigurationChange:
        return "routeConfigurationChange"
    @unknown default:
        return "\(reason.rawValue)"
    }
}

func nativeAudioSessionCategory(_ category: AudioSessionCategory) -> AVAudioSession.Category {
    switch category {
    case .ambient:
        return .ambient
    case .playback:
        return .playback
    case .playAndRecord:
        return .playAndRecord
    }
}

func nativeAudioSessionMode(_ mode: AudioSessionMode) -> AVAudioSession.Mode {
    switch mode {
    case .default:
        return .default
    case .voiceChat:
        return .voiceChat
    case .videoChat:
        return .videoChat
    case .videoRecording:
        return .videoRecording
    }
}

func nativeAudioSessionCategoryOptions(_ options: AudioSessionCategoryOptions) -> AVAudioSession.CategoryOptions {
    var result: AVAudioSession.CategoryOptions = []
    if options.contains(.mixWithOthers) {
        result.insert(.mixWithOthers)
    }
    if options.contains(.allowBluetoothHFP) {
        #if canImport(AlarmKit) //Xcode 26
        result.insert(.allowBluetoothHFP)
        #else
        result.insert(.allowBluetooth)
        #endif
    }
    if options.contains(.allowBluetoothA2DP) {
        result.insert(.allowBluetoothA2DP)
    }
    return result
}

private let bluetoothPortTypes = Set<AVAudioSession.Port>([.bluetoothA2DP, .bluetoothLE, .bluetoothHFP])

private extension AudioSessionOutput {
    init(description: AudioSessionRoutePort) {
        var type: AudioSessionPortType = .generic
        if bluetoothPortTypes.contains(description.portType) {
            type = .bluetooth
        } else if description.uid == "Wired Headphones" || description.uid == "Wired Microphone" {
            type = .wired
        }

        self = .port(AudioSessionPort(uid: description.uid, name: description.name, type: type))
    }
}

/// The fields of an `AVAudioSessionPortDescription` that route classification reads. The system
/// type cannot be constructed, so this is what tests describe a route with.
public struct AudioSessionRoutePort: Equatable {
    public let portType: AVAudioSession.Port
    public let uid: String
    public let name: String

    public init(portType: AVAudioSession.Port, uid: String, name: String) {
        self.portType = portType
        self.uid = uid
        self.name = name
    }

    init(_ description: AVAudioSessionPortDescription) {
        self.init(portType: description.portType, uid: description.uid, name: description.portName)
    }
}

/// A snapshot of `AVAudioSession`'s route: `currentRoute.outputs`, `currentRoute.inputs` and `availableInputs`.
public struct AudioSessionRoute: Equatable {
    public let outputs: [AudioSessionRoutePort]
    public let inputs: [AudioSessionRoutePort]
    public let availableInputs: [AudioSessionRoutePort]?

    public init(outputs: [AudioSessionRoutePort], inputs: [AudioSessionRoutePort], availableInputs: [AudioSessionRoutePort]?) {
        self.outputs = outputs
        self.inputs = inputs
        self.availableInputs = availableInputs
    }

    init(_ session: AVAudioSession) {
        self.init(
            outputs: session.currentRoute.outputs.map(AudioSessionRoutePort.init),
            inputs: session.currentRoute.inputs.map(AudioSessionRoutePort.init),
            availableInputs: session.availableInputs?.map(AudioSessionRoutePort.init)
        )
    }
}

/// The outputs a call offers in its audio menu, and the one it shows as current, for `route`.
/// `hasLoudspeaker` is whether the device has a receiver besides its speaker (an iPhone). A device without one (an iPad)
/// offers its speaker as `.speaker`, not `.builtin`: it has no other built-in route, `.builtin` only resets the output
/// override (which leaves the sound in wired headphones), and `.speaker` is what its route reports as current, so a
/// two-item toggle can always go back.
public func audioSessionOutputs(route: AudioSessionRoute, hasLoudspeaker: Bool) -> (available: [AudioSessionOutput], current: AudioSessionOutput) {
    var availableOutputs: [AudioSessionOutput] = []
    var activeOutput: AudioSessionOutput = .builtin

    if let availableInputs = route.availableInputs {
        var hasHeadphones = false
        var hasBluetoothHeadphones = false

        var headphonesAreActive = false
        loop: for currentOutput in route.outputs {
            switch currentOutput.portType {
            // A USB output is headphones (USB-C headphones, EarPods or a DAC): with the built-in microphone in use
            // the route is not the receiver.
            case .headphones, .usbAudio, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
                headphonesAreActive = true
                hasHeadphones = true
                hasBluetoothHeadphones = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains(currentOutput.portType)
                activeOutput = .headphones
                break loop
            default:
                break
            }
        }

        // While the sound is in wired headphones but the built-in microphone is in use (`.builtin` applied on a
        // device without a receiver, as at a call's start), the headset's microphone stays an item of its own, as
        // before: it is the way back to it.
        let keepsWiredHeadsetInputSeparate = headphonesAreActive && route.inputs.contains(where: { $0.portType == .builtInMic })

        for input in availableInputs {
            var isActive = false
            for currentInput in route.inputs {
                if currentInput.uid == input.uid {
                    isActive = true
                }
            }

            if input.portType == .builtInMic {
                if isActive && !headphonesAreActive {
                    activeOutput = .builtin
                    inner: for currentOutput in route.outputs {
                        if currentOutput.portType == .builtInSpeaker {
                            activeOutput = .speaker
                            break inner
                        }
                    }
                }
                continue
            }
            if !keepsWiredHeadsetInputSeparate && isWiredHeadsetInput(input, route: route) {
                // The microphone of the wired headset is the "Headphones" route, not an output of its own.
                if isActive {
                    activeOutput = .headphones
                }
                hasHeadphones = true
                continue
            }
            let output = AudioSessionOutput(description: input)
            availableOutputs.append(output)
            if isActive {
                activeOutput = output
            }
        }

        if hasLoudspeaker {
            availableOutputs.insert(.speaker, at: 0)
        }

        if hasHeadphones && !hasBluetoothHeadphones {
            availableOutputs.insert(.headphones, at: 0)
        }
        availableOutputs.insert(hasLoudspeaker ? .builtin : .speaker, at: 0)
    }
    
    return (availableOutputs, activeOutput)
}

/// The microphone of a wired headset: a headset microphone, or a USB audio input while wired or USB
/// headphones are the output (USB-C EarPods; a separate USB microphone next to wired headphones is taken
/// for one too). A USB input without them is a microphone of its own.
///
/// Not while a Bluetooth device is the output: an A2DP-only device reads as "Headphones" too, so the
/// wired headset is then offered, and selected, by its microphone port, as before.
private func isWiredHeadsetInput(_ input: AudioSessionRoutePort, route: AudioSessionRoute) -> Bool {
    if route.outputs.contains(where: { bluetoothPortTypes.contains($0.portType) }) {
        return false
    }
    switch input.portType {
    case .headsetMic:
        return true
    case .usbAudio:
        return route.outputs.contains(where: { $0.portType == .headphones || $0.portType == .usbAudio })
    default:
        return false
    }
}

/// The input to prefer when the user picks "Headphones": the wired headset's microphone, which takes
/// the call's output to the headset as well. Nil when no wired headset microphone is available.
public func audioSessionWiredHeadsetInput(route: AudioSessionRoute) -> AudioSessionRoutePort? {
    return route.availableInputs?.first(where: { isWiredHeadsetInput($0, route: route) })
}

/// Whether the current route outputs to headphones or a Bluetooth headset.
func isAudioSessionHeadsetConnected() -> Bool {
    let route = AVAudioSession.sharedInstance().currentRoute
    for desc in route.outputs {
        if desc.portType == .headphones || desc.portType == .bluetoothA2DP || desc.portType == .bluetoothHFP || desc.portType == .bluetoothLE {
            return true
        }
    }

    return false
}

/// The outputs the user can pick from and the one in use, as the call UI shows them.
func readAudioSessionOutputs(hasLoudspeaker: Bool) -> (available: [AudioSessionOutput], current: AudioSessionOutput) {
    return audioSessionOutputs(route: AudioSessionRoute(AVAudioSession.sharedInstance()), hasLoudspeaker: hasLoudspeaker)
}

/// Owned by one session and used only on its queue. A recording admitted
/// alongside a call never becomes the route owner. Only release a selection
/// this instance actually made and never replace another preferred input.
final class AudioSessionMicrophonePreference {
    private var owner: Int32?
    private var selectedUID: String?
    private var selectedOutputUID: String?
    private var automaticMicOutputUID: String?
    private var active = false
    private var selecting = false
    private var waitingForInput = false
    private var yielded = false
    private(set) var preserveStereo = false

    var requested: Bool { self.owner != nil }

    func prepare(id: Int32, enabled: Bool, type: ManagedAudioSessionType, outputMode: AudioSessionOutputMode) {
        guard enabled, !type.isPlay, !(type.isRecord && ManagedAudioSessionImpl.respectsSystemRecordingInput) else {
            self.end()
            return
        }
        switch outputMode {
        case .custom(.headphones), .custom(.port):
            // These buttons choose a specific headset or external input.
            self.end()
            return
        default:
            break
        }
        guard self.owner != id else { return }
        self.end()
        self.owner = id
        // HFP couples the mic to the output, and wins over A2DP when
        // both are enabled. Preserve an *existing* stereo output for
        // recordings. Calls must keep WebRTC's exact configuration.
        if type.isRecord, outputMode == .system {
            let session = AVAudioSession.sharedInstance()
            self.preserveStereo = session.preferredInput == nil &&
                session.currentRoute.outputs.contains(where: { $0.portType == .bluetoothA2DP })
        }
    }

    func configuration(_ base: AudioSessionConfiguration) -> AudioSessionConfiguration {
        guard self.preserveStereo, !base.isCall, base.category == .playAndRecord else { return base }
        var result = base
        result.options.remove(.allowBluetoothHFP)
        result.options.insert(.allowBluetoothA2DP)
        return result
    }

    func activate() {
        guard self.requested else { return }
        if !self.active, self.selectedUID != nil, AVAudioSession.sharedInstance().preferredInput == nil {
            // Media services and interruptions may discard the old port.
            self.selectedUID = nil
            self.selectedOutputUID = nil
        }
        self.active = true
        self.select()
    }

    func suspend() {
        self.active = false
    }

    func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard self.active, !self.selecting, !self.yielded else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .wakeFromSleep:
            self.select()
        case .categoryChange where self.waitingForInput, .routeConfigurationChange where self.waitingForInput:
            // The input list can first become available after activation
            // without a category change. Retry only the pending selection.
            self.select()
        default:
            // setPreferredInput itself can emit an override. Do not retry
            // on it or fight a later selection from Control Center.
            let session = AVAudioSession.sharedInstance()
            if let uid = self.selectedUID {
                let route = session.currentRoute
                guard session.preferredInput?.uid != uid ||
                      (!route.outputs.isEmpty && route.outputs.first?.uid != self.selectedOutputUID) ||
                      (!route.inputs.isEmpty && !route.inputs.contains(where: { $0.uid == uid })) else { return }
                self.yielded = true
                self.releaseSelection()
            } else if reason == .override, let output = self.automaticMicOutputUID {
                // The system can initially supply the built-in mic without
                // setting preferredInput. Respect a later manual input change
                // even if the output and preferredInput stay unchanged.
                let route = session.currentRoute
                if route.outputs.first?.uid == output && !route.inputs.isEmpty &&
                   !route.inputs.contains(where: { $0.portType == .builtInMic }) {
                    self.yielded = true
                }
            }
        }
    }

    private func select() {
        guard !self.yielded, !self.selecting else { return }
        self.selecting = true
        defer { self.selecting = false }
        self.waitingForInput = false
        self.automaticMicOutputUID = nil
        let session = AVAudioSession.sharedInstance()
        guard session.category == .playAndRecord else { self.waitingForInput = true; return }
        let route = session.currentRoute
        if route.outputs.isEmpty {
            // Some devices provide no route at activation or unplug time.
            // Wait for the next category/route notification, without polling.
            self.releaseSelection()
            self.waitingForInput = session.preferredInput == nil
            return
        }
        if let uid = self.selectedUID, session.preferredInput?.uid != uid {
            self.selectedUID = nil
            self.selectedOutputUID = nil
            self.yielded = true
            return
        }
        // Leave hands-free, car, hearing-aid, external display and unknown
        // routes alone. An input switch there can redirect the conversation.
        guard route.outputs.count == 1, let output = route.outputs.first,
              [.builtInReceiver, .builtInSpeaker, .headphones, .usbAudio, .bluetoothA2DP].contains(output.portType) else {
            self.releaseSelection()
            return
        }
        if self.selectedUID != nil { self.selectedOutputUID = output.uid }
        guard session.preferredInput == nil else { return }
        if route.inputs.contains(where: { $0.portType == .builtInMic }) {
            self.automaticMicOutputUID = output.uid
            return
        }
        guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            self.waitingForInput = true
            return
        }
        do {
            try session.setPreferredInput(mic)
            self.selectedUID = mic.uid
            self.selectedOutputUID = output.uid
            let result = session.currentRoute
            if result.outputs.count != 1 || result.outputs.first?.uid != output.uid {
                self.releaseSelection()
                self.yielded = true
            }
        } catch {
            managedAudioSessionLog("Built-in microphone unavailable, keeping the system route")
        }
    }

    private func releaseSelection() {
        guard let uid = self.selectedUID else { return }
        self.selectedUID = nil
        self.selectedOutputUID = nil
        let session = AVAudioSession.sharedInstance()
        if session.preferredInput?.uid == uid { try? session.setPreferredInput(nil) }
    }

    func end(id: Int32? = nil) {
        guard let owner = self.owner, id == nil || id == owner else { return }
        self.active = false
        self.waitingForInput = false
        self.automaticMicOutputUID = nil
        self.owner = nil
        self.preserveStereo = false
        self.yielded = false
        self.releaseSelection()
    }
}

/// "Headphones" includes a wired headset's microphone (see `audioSessionOutputs`), so choosing it
/// clears a loudspeaker override and pins that microphone, which also moves the output to the headset.
/// Without a headset microphone only the override is cleared, which leaves the sound in connected headphones.
private func preferWiredHeadsetInput() {
    let session = AVAudioSession.sharedInstance()
    do {
        try session.overrideOutputAudioPort(.none)
    } catch let e {
        managedAudioSessionLog("ManagedAudioSession clearing the output override for headphones failed: \(e)")
    }
    guard let input = audioSessionWiredHeadsetInput(route: AudioSessionRoute(session)), let route = session.availableInputs?.first(where: { $0.uid == input.uid }) else {
        managedAudioSessionLog("ManagedAudioSession no wired headset input to pin for headphones")
        return
    }
    managedAudioSessionLog("ManagedAudioSession pinning preferred input -> \(describeAudioPort(route)) for headphones")
    do {
        try session.setPreferredInput(route)
    } catch let e {
        managedAudioSessionLog("ManagedAudioSession pinning the headset input failed: \(e)")
    }
}

/// Applies a call's output selection to the session CallKit activated.
func applyVoiceChatOutputModeToAudioSession(outputMode: AudioSessionOutputMode) {
    managedAudioSessionLog("applyVoiceChatOutputModeInCurrentAudioSession \(outputMode)")

    do {
        var resetToBuiltin = false
        switch outputMode {
        case .system:
            resetToBuiltin = true
        case let .custom(output):
            switch output {
            case .builtin:
                resetToBuiltin = true
            case .speaker:
                if let routes = AVAudioSession.sharedInstance().availableInputs {
                    for route in routes {
                        if route.portType == .builtInMic {
                            let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                            break
                        }
                    }
                }
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            case .headphones:
                preferWiredHeadsetInput()
            case let .port(port):
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                if let routes = AVAudioSession.sharedInstance().availableInputs {
                    for route in routes {
                        if route.uid == port.uid {
                            let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                            break
                        }
                    }
                }
            }
        case .speakerIfNoHeadphones:
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        }

        if resetToBuiltin {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
            if let routes = AVAudioSession.sharedInstance().availableInputs {
                for route in routes {
                    if route.portType == .builtInMic {
                        let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                        break
                    }
                }
            }
        }
    } catch let e {
        managedAudioSessionLog("applyVoiceChatOutputModeInCurrentAudioSession error: \(e)")
    }
}

/// Points the active session's output (and, for recording and calls, input) where `outputMode`
/// asks for `type`.
func applyAudioSessionOutputMode(_ outputMode: AudioSessionOutputMode, type: ManagedAudioSessionType, isHeadsetPluggedIn: Bool, prefersBuiltInMicrophone: Bool = false) throws {
    managedAudioSessionLog("ManagedAudioSession setup \(outputMode) for \(type)")
    managedAudioSessionLog("ManagedAudioSession input before setupOutputMode: \(audioInputStateDescription()) headset=\(isHeadsetPluggedIn) options=\(AVAudioSession.sharedInstance().categoryOptions.rawValue)")
    defer {
        managedAudioSessionLog("ManagedAudioSession input after setupOutputMode: \(audioInputStateDescription())")
    }
    var resetToBuiltin = false
    switch outputMode {
    case .system:
        resetToBuiltin = true
    case let .custom(output):
        switch output {
            case .builtin:
                resetToBuiltin = true
            case .speaker:
                if type == .voiceCall {
                    if let routes = AVAudioSession.sharedInstance().availableInputs {
                        for route in routes {
                            if route.portType == .builtInMic {
                                let _ = try?  AVAudioSession.sharedInstance().setInputDataSource(route.selectedDataSource)
                                let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                                break
                            }
                        }
                    }
                }
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            case .headphones:
                preferWiredHeadsetInput()
            case let .port(port):
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                if let routes = AVAudioSession.sharedInstance().availableInputs {
                    for route in routes {
                        if route.uid == port.uid {
                            let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                            break
                        }
                    }
                }
        }
    case .speakerIfNoHeadphones:
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
    }

    if !prefersBuiltInMicrophone, case let .record(_, video, _) = type, video, let input = AVAudioSession.sharedInstance().availableInputs?.first {
        managedAudioSessionLog("ManagedAudioSession picking a data source on the first available input \(describeAudioPort(input))")
        if let dataSources = input.dataSources {
            for source in dataSources {
                if source.dataSourceName.contains("Bottom") {
                    try? input.setPreferredDataSource(source)
                    break
                }
            }
        }
    }

    if resetToBuiltin {
        if prefersBuiltInMicrophone, type.isRecord, outputMode == .system {
            // The cached headset bit predates activation and misses USB.
            // Never turn this input preference into a speaker override.
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            guard outputs.count == 1, let port = outputs.first?.portType,
                  port == .builtInSpeaker || port == .builtInReceiver else { return }
        }
        var updatedType = type
        if case .record(false, let video, let withOthers) = updatedType, isHeadsetPluggedIn {
            updatedType = .record(speaker: true, video: video, withOthers: withOthers)
        }
        switch updatedType {
            case .record(false, _, _):
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            case .voiceCall, .playWithPossiblePortOverride, .record(true, _, _):
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                if prefersBuiltInMicrophone { break }
                if ManagedAudioSessionImpl.respectsSystemRecordingInput, updatedType.isRecord {
                    // Recording follows the system-wide microphone selection. Pinning a preferred
                    // input here would override the user's choice (Settings ▸ Sounds & Haptics ▸
                    // Input, or the Control Center input picker), so clear any preference this
                    // app set earlier instead.
                    managedAudioSessionLog("ManagedAudioSession following the system input selection for \(updatedType), clearing the preferred input")
                    let _ = try? AVAudioSession.sharedInstance().setPreferredInput(nil)
                } else if let routes = AVAudioSession.sharedInstance().availableInputs {
                    var alreadySet = false
                    if isHeadsetPluggedIn {
                        if case .voiceCall = updatedType, case .custom(.builtin) = outputMode {
                        } else {
                            loop: for route in routes {
                                switch route.portType {
                                case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
                                    managedAudioSessionLog("ManagedAudioSession pinning preferred input -> \(describeAudioPort(route)) for \(updatedType)")
                                    let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                                    alreadySet = true
                                    break loop
                                default:
                                    break
                                }
                            }
                        }
                    }
                    if !alreadySet {
                        for route in routes {
                            if route.portType == .builtInMic {
                                if case .record = updatedType, isHeadsetPluggedIn {
                                } else {
                                    //let _ = try? AVAudioSession.sharedInstance().setPreferredInput(route)
                                    let _ = try? AVAudioSession.sharedInstance().setInputDataSource(nil)
                                }
                                break
                            }
                        }
                    }
                }
            default:
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        }
    }
}

/// The `AVAudioSession` operations `ConcurrentManagedAudioSession` performs, so its tests can
/// record the exact sequence instead of reconfiguring the test process's session.
protocol AudioSessionBackend: AnyObject {
    var microphonePreference: AudioSessionMicrophonePreference? { get }
    /// Sets the category with its full option set (options are not sticky across category changes)
    /// and the mode. For a call, re-applies the category when the options did not stick.
    func setConfiguration(_ configuration: AudioSessionConfiguration) throws
    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws
    /// See `applyAudioSessionOutputMode`.
    func applyOutputMode(_ outputMode: AudioSessionOutputMode, type: ManagedAudioSessionType, isHeadsetPluggedIn: Bool) throws
    /// Clears the output override and the preferred input once the session is released.
    func clearRouteSelection() throws
    func isHeadsetConnected() -> Bool
    func readOutputs(hasLoudspeaker: Bool) -> (available: [AudioSessionOutput], current: AudioSessionOutput)
    var outputVolume: Float { get }
    var isOtherAudioPlaying: Bool { get }
}

extension AudioSessionBackend {
    var microphonePreference: AudioSessionMicrophonePreference? { nil }
}

final class SystemAudioSessionBackend: AudioSessionBackend {
    let microphonePreference: AudioSessionMicrophonePreference? = AudioSessionMicrophonePreference()

    func setConfiguration(_ configuration: AudioSessionConfiguration) throws {
        let session = AVAudioSession.sharedInstance()
        let category = nativeAudioSessionCategory(configuration.category)
        let options = nativeAudioSessionCategoryOptions(configuration.options)
        try session.setCategory(category, options: options)
        try session.setMode(nativeAudioSessionMode(configuration.mode))
        if configuration.isCall && session.categoryOptions != options {
            managedAudioSessionLog("ManagedAudioSession resetting options")
            try session.setCategory(category, options: options)
        }
    }

    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
        try AVAudioSession.sharedInstance().setActive(active, options: notifyOthersOnDeactivation ? [.notifyOthersOnDeactivation] : [])
    }

    func applyOutputMode(_ outputMode: AudioSessionOutputMode, type: ManagedAudioSessionType, isHeadsetPluggedIn: Bool) throws {
        try applyAudioSessionOutputMode(outputMode, type: type, isHeadsetPluggedIn: isHeadsetPluggedIn,
            prefersBuiltInMicrophone: self.microphonePreference?.requested == true)
    }

    func clearRouteSelection() throws {
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        try AVAudioSession.sharedInstance().setPreferredInput(nil)
    }

    func isHeadsetConnected() -> Bool {
        return isAudioSessionHeadsetConnected()
    }

    func readOutputs(hasLoudspeaker: Bool) -> (available: [AudioSessionOutput], current: AudioSessionOutput) {
        return readAudioSessionOutputs(hasLoudspeaker: hasLoudspeaker)
    }

    var outputVolume: Float {
        return AVAudioSession.sharedInstance().outputVolume
    }

    var isOtherAudioPlaying: Bool {
        return AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint
    }
}
