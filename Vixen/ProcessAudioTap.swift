import Foundation
import CoreAudio
import AVFoundation

/// Per-process volume control via CATapDescription (macOS 14.2+).
///
/// CATapDescription taps do not deliver audio via a raw IO proc's inInputData.
/// Audio is only accessible through AVAudioEngine's AudioUnit render path.
///
/// Flow:
///   Process audio ──[mutedWhenTapped]──▶ CATap
///   CATap ──▶ Aggregate (tap input + default output sub-device)
///   AVAudioEngine (I/O = aggregate): inputNode ──▶ mixer ──▶ outputNode ──▶ speakers
final class ProcessAudioTap {
    let processObjectID: AudioObjectID

    private var tapObjectID:       AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioDeviceID = kAudioObjectUnknown
    private let engine = AVAudioEngine()
    private let mixer  = AVAudioMixerNode()

    // Diagnostics — written from audio thread, read from main.
    private let diagLock = NSLock()
    private var _maxSample: Float = 0
    private var _tapCalls:  Int   = 0
    private var _engineDevice: AudioDeviceID = kAudioObjectUnknown

    var diagInfo: String {
        diagLock.lock(); defer { diagLock.unlock() }
        let running = engine.isRunning ? "on" : "off"
        let devMatch = (_engineDevice == aggregateDeviceID) ? "ok" : "mismatch(\(_engineDevice))"
        return "eng:\(running) dev:\(devMatch)\ncalls:\(_tapCalls)\nmax:\(String(format: "%.4f", _maxSample))"
    }

    private(set) var isMuted = false
    var volume: Float = 1.0 { didSet { applyGain() } }
    func setMuted(_ muted: Bool) { isMuted = muted; applyGain() }
    private func applyGain() { mixer.outputVolume = isMuted ? 0 : volume }

    // MARK: - Init / teardown

    init(processObjectID: AudioObjectID, name: String) throws {
        self.processObjectID = processObjectID
        do    { try setup(name: name) }
        catch { teardown(); throw error }
    }

    private func setup(name: String) throws {
        // 1 ─ Create process tap.
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        tapDesc.muteBehavior = .mutedWhenTapped
        tapDesc.name = "Vixen.\(name)"
        var status = AudioHardwareCreateProcessTap(tapDesc, &tapObjectID)
        guard status == noErr else { throw TapError.createTap(status) }

        // 2 ─ Tap UID.
        let tapUID = try readStringProperty(tapObjectID, selector: kAudioTapPropertyUID)

        // 3 ─ Default output device UID.
        var outDevID = AudioDeviceID(kAudioObjectUnknown)
        var sysAddr  = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain)
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                   &sysAddr, 0, nil, &sz, &outDevID)
        let outUID = try readStringProperty(outDevID, selector: kAudioDevicePropertyDeviceUID)

        // 4 ─ Aggregate: tap input + output sub-device.
        //     The output sub-device gives AVAudioEngine's IO unit an output stream
        //     to initialise against; without it the engine fails with -10875.
        let aggUID  = "com.vixen.agg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceUIDKey:             aggUID,
            kAudioAggregateDeviceNameKey:            "Vixen: \(name)",
            kAudioAggregateDeviceTapListKey:         [[kAudioSubTapUIDKey: tapUID]],
            kAudioAggregateDeviceSubDeviceListKey:   [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceMasterSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey:       1,
        ]
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateDeviceID)
        guard status == noErr else { throw TapError.createAggregate(status) }

        // 5 ─ Point AVAudioEngine at the aggregate BEFORE starting.
        //     Set kAudioOutputUnitProperty_CurrentDevice on inputNode's AudioUnit.
        //     inputNode and outputNode share one AUHAL on macOS; this routes
        //     tap audio in and physical speakers out.
        engine.attach(mixer)
        guard let ioUnit = engine.inputNode.audioUnit else {
            throw TapError.createAggregate(-1)   // should never happen
        }
        var devID = aggregateDeviceID
        let setErr = AudioUnitSetProperty(
            ioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard setErr == noErr else { throw TapError.setDevice(setErr) }

        // 6 ─ Wire: inputNode ──▶ mixer ──▶ outputNode.
        engine.connect(engine.inputNode, to: mixer, format: nil)
        engine.connect(mixer, to: engine.outputNode, format: nil)

        // 7 ─ Diagnostic tap on the mixer output: records max sample and call count.
        //     Mixer fires regardless of inputNode permission state.
        mixer.installTap(onBus: 0, bufferSize: 512, format: nil) { [weak self] buf, _ in
            guard let self else { return }
            var mx: Float = 0
            if let ch = buf.floatChannelData {
                let n = Int(buf.frameLength)
                for i in 0..<min(n, 256) {
                    let a = ch[0][i]; let abs = a < 0 ? -a : a
                    if abs > mx { mx = abs }
                }
            }
            self.diagLock.lock()
            self._maxSample = mx
            self._tapCalls += 1
            self.diagLock.unlock()
        }

        // 8 ─ Start.
        try engine.start()

        // Record what device the engine is actually using (for diagnostic).
        var readback = AudioDeviceID(0)
        var rdSz = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioUnitGetProperty(ioUnit, kAudioOutputUnitProperty_CurrentDevice,
                             kAudioUnitScope_Global, 0, &readback, &rdSz)
        _engineDevice = readback
    }

    private func teardown() {
        if engine.isRunning {
            mixer.removeTap(onBus: 0)
            engine.stop()
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapObjectID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapObjectID)
        }
    }

    deinit { teardown() }

    // MARK: - Helpers

    private func readStringProperty(_ objectID: AudioObjectID,
                                    selector: AudioObjectPropertySelector) throws -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain)
        var ref: Unmanaged<CFString>? = nil
        var sz  = UInt32(MemoryLayout<CFTypeRef>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &sz, &ref)
        guard status == noErr, let str = ref?.takeRetainedValue() as String? else {
            throw TapError.noUID(selector)
        }
        return str
    }

    enum TapError: LocalizedError {
        case createTap(OSStatus)
        case noUID(AudioObjectPropertySelector)
        case createAggregate(OSStatus)
        case setDevice(OSStatus)

        var errorDescription: String? {
            switch self {
            case .createTap(let s):        return "createTap(\(s))"
            case .noUID(let sel):          return "noUID(\(sel))"
            case .createAggregate(let s):  return "createAggregate(\(s))"
            case .setDevice(let s):        return "setDevice(\(s))"
            }
        }
    }
}
