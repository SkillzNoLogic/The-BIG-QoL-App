import CoreAudio
import Foundation
import QoLCore

/// System audio recording consent. There is no public way to ask, so the TCC functions are looked up at runtime.
enum AudioCapturePermission {
    enum Status { case granted, denied, undetermined, unknown }
    private static let service = "kTCCServiceAudioCapture" as CFString
    nonisolated(unsafe) private static let lib = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    /// Never prompts.
    static var status: Status {
        guard let s = dlsym(lib, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(s, to: (@convention(c) (CFString, CFDictionary?) -> Int).self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }
    /// Prompts. Only in response to a click.
    static func request(_ done: @escaping @Sendable (Bool) -> Void) {
        guard !Settings.isTesting, let s = dlsym(lib, "TCCAccessRequest") else { return done(false) }
        typealias Reply = @convention(block) (Bool) -> Void
        unsafeBitCast(s, to: (@convention(c) (CFString, CFDictionary?, Reply) -> Void).self)(service, nil) { done($0) }
    }
}

struct EngineSpec: Hashable {
    var app: String
    var processes: [AudioObjectID]
    var outputUID: String
    /// Part of the identity: a format change needs a fresh engine.
    var sampleRate: Double
}

/// Everything the audio thread touches. Owned by the engine, freed only after the IO proc is destroyed.
final class TapRenderer {
    static let maxFrames = 8192
    let params: UnsafeMutablePointer<AudioParams>
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames), right = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private var dsp: DSPChain
    private let pair: (Int, Int)

    /// `pair`: zero-based output channels for left and right.
    init(rate: Double, params: AudioParams, pair: (Int, Int) = (0, 1)) {
        self.params = .allocate(capacity: 1); self.params.initialize(to: params)
        dsp = DSPChain(rate: rate); self.pair = pair
        left.initialize(repeating: 0, count: Self.maxFrames); right.initialize(repeating: 0, count: Self.maxFrames)
    }
    deinit { params.deallocate(); left.deallocate(); right.deallocate() }

    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let out = UnsafeMutableAudioBufferListPointer(output)
        for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        // The device's own inputs come first, the tap is the last stream.
        let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let last = inp.last, let data = last.mData?.assumingMemoryBound(to: Float.self), last.mNumberChannels > 0 else { return }
        let ch = Int(last.mNumberChannels), n = min(Int(last.mDataByteSize) / (4 * ch), Self.maxFrames)
        for i in 0..<n { left[i] = data[i * ch]; right[i] = ch > 1 ? data[i * ch + 1] : data[i * ch] }
        dsp.process(left, right, n, params.pointee)
        var total = 0
        for b in out { total += Int(b.mNumberChannels) }
        if total == 1, let d = out[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<min(n, Int(out[0].mDataByteSize) / 4) { d[i] = (left[i] + right[i]) * 0.5 }
            return
        }
        var first = 0
        for b in out {
            let c = Int(b.mNumberChannels); defer { first += c }
            guard c > 0, let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let frames = min(n, Int(b.mDataByteSize) / (4 * c))
            if pair.0 >= first, pair.0 < first + c { let o = pair.0 - first; for i in 0..<frames { d[i * c + o] = left[i] } }
            if pair.1 >= first, pair.1 < first + c { let o = pair.1 - first; for i in 0..<frames { d[i * c + o] = right[i] } }
        }
    }
}

private let renderProc: AudioDeviceIOProc = { _, _, input, _, output, _, ctx in
    guard let ctx else { return noErr }
    Unmanaged<TapRenderer>.fromOpaque(ctx).takeUnretainedValue().render(input, output)
    return noErr
}

/// One app's audio: process tap → private aggregate device → DSP → real output device.
/// The tap mutes the app only while we are reading it, and both objects are private to this process,
/// so if we crash Core Audio removes them and the app is heard normally again. Use from one serial queue.
final class TapEngine {
    let spec: EngineSpec
    private let renderer: TapRenderer
    private var tap = AudioObjectID(kAudioObjectUnknown), device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var running = false

    init(_ spec: EngineSpec, outputDevice: AudioObjectID, params: AudioParams) throws {
        self.spec = spec
        let s = HAL.array(outputDevice, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput), UInt32(0))
        let pair = s.count == 2 && s[0] > 0 && s[1] > 0 ? (Int(s[0]) - 1, Int(s[1]) - 1) : (0, 1)
        renderer = TapRenderer(rate: spec.sampleRate, params: params, pair: pair)
        guard !Settings.isTesting else { return }
        do { try build() } catch { stop(); throw error }
    }
    deinit { stop() }

    private func check(_ s: OSStatus, _ what: String) throws {
        guard s == noErr else { throw FeatureError("\(what) failed (error \(s)).") }
    }
    private func build() throws {
        let d = CATapDescription(stereoMixdownOfProcesses: spec.processes)
        d.uuid = UUID(); d.name = "BIG QoL – \(spec.app)"; d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(d, &tap), "Listening to the app")
        let uid = AudioSystem.aggregatePrefix + UUID().uuidString
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BIG QoL", kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: spec.outputUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: spec.outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device), "Creating the audio route")
        try check(AudioDeviceCreateIOProcID(device, renderProc, Unmanaged.passUnretained(renderer).toOpaque(), &proc), "Preparing playback")
        useOnlyTapInput()
        try check(AudioDeviceStart(device, proc), "Starting playback")
        running = true
    }
    /// A headset has its own microphone stream. Reading it would light the recording indicator and can drop
    /// Bluetooth to call quality, so every input except the tap is switched off.
    private func useOnlyTapInput() {
        guard let proc else { return }
        var a = HAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let streams = HAL.array(device, HAL.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput), AudioObjectID(0)).count
        guard streams > 1 else { return }
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let size = header + streams * 4
        let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8); defer { p.deallocate() }
        memset(p, 0, size)
        p.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        p.storeBytes(of: UInt32(streams), toByteOffset: 8, as: UInt32.self)
        p.storeBytes(of: 1, toByteOffset: header + (streams - 1) * 4, as: UInt32.self)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(size), p)
    }
    /// The audio thread reads these plain floats; a torn read between two fields is harmless.
    func update(_ p: AudioParams) { renderer.params.pointee = p }

    func stop() {
        if device != kAudioObjectUnknown {
            if let proc {
                if running { AudioDeviceStop(device, proc) }
                AudioDeviceDestroyIOProcID(device, proc) // returns once the callback has finished
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; device = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown); running = false
    }
}
