import Foundation
import CoreAudio

/// Per-process volume control via CATapDescription (macOS 14.2+).
///
/// Architecture:
///   Process audio  ──[muted by tap]──▶  Tap (input of aggregate)
///   Aggregate IO proc reads tap audio, scales by `volume`, writes to
///   the aggregate's output sub-device (system default output).
///
///   No AVAudioEngine — pure CoreAudio HAL callback.
final class ProcessAudioTap {
    let processObjectID: AudioObjectID

    private var tapObjectID:       AudioObjectID      = kAudioObjectUnknown
    private var aggregateDeviceID: AudioDeviceID      = kAudioObjectUnknown
    private var ioProcID:          AudioDeviceIOProcID?

    // Raw state struct that the real-time IO callback reads safely.
    private let statePtr: UnsafeMutablePointer<State>

    struct State {
        var volume: Float = 1.0
        var muted:  Bool  = false
        var ioProcCalls: Int = 0       // diagnostic: incremented each IO proc call
        var lastNIn:  Int = 0          // diagnostic: input buffer count
        var lastNOut: Int = 0          // diagnostic: output buffer count
        var effectiveGain: Float { muted ? 0 : volume }
    }

    /// Diagnostic info — read from UI to understand what the IO proc is doing.
    var diagnosticInfo: String {
        let s = statePtr.pointee
        return "calls=\(s.ioProcCalls) in=\(s.lastNIn) out=\(s.lastNOut)"
    }

    var volume: Float {
        get { statePtr.pointee.volume }
        set { statePtr.pointee.volume = max(0, min(1, newValue)) }
    }
    private(set) var isMuted = false
    func setMuted(_ muted: Bool) { isMuted = muted; statePtr.pointee.muted = muted }

    // MARK: - Init / teardown

    init(processObjectID: AudioObjectID, name: String) throws {
        self.processObjectID = processObjectID
        statePtr = .allocate(capacity: 1)
        statePtr.initialize(to: State())
        do    { try setup(name: name) }
        catch { statePtr.deinitialize(count: 1); statePtr.deallocate(); throw error }
    }

    private func setup(name: String) throws {
        // 1 ─ Create the process tap (mutes source while we're reading).
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        tapDesc.muteBehavior = .mutedWhenTapped
        tapDesc.name = "Vixen.\(name)"

        var status = AudioHardwareCreateProcessTap(tapDesc, &tapObjectID)
        guard status == noErr else { throw TapError.createTap(status) }

        // 2 ─ Read the tap's UID for the aggregate descriptor.
        let tapUID = try readStringProperty(tapObjectID,
                                            selector: kAudioTapPropertyUID)

        // 3 ─ Read the default output device UID.
        var outDevID = AudioDeviceID(kAudioObjectUnknown)
        var sysAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope:    kAudioObjectPropertyScopeGlobal,
                                                 mElement:  kAudioObjectPropertyElementMain)
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, &sz, &outDevID)
        let outUID = try readStringProperty(outDevID, selector: kAudioDevicePropertyDeviceUID)

        // 4 ─ Build an aggregate device: tap for input, output device for output.
        let aggUID = "com.vixen.agg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceUIDKey:           aggUID,
            kAudioAggregateDeviceNameKey:          "Vixen: \(name)",
            kAudioAggregateDeviceTapListKey:       [[kAudioSubTapUIDKey: tapUID]],
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceMasterSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey:     1,
        ]
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateDeviceID)
        guard status == noErr else { throw TapError.createAggregate(status) }

        // 5 ─ Install IO proc: copy tap → output with volume scaling.
        let rawState = statePtr
        let ioProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, _, userData in
            let state = userData!.assumingMemoryBound(to: ProcessAudioTap.State.self)
            state.pointee.ioProcCalls &+= 1

            let nIn  = Int(inInput.pointee.mNumberBuffers)
            let nOut = Int(outOutput.pointee.mNumberBuffers)
            state.pointee.lastNIn  = nIn
            state.pointee.lastNOut = nOut

            let gain = state.pointee.effectiveGain

            withUnsafePointer(to: inInput.pointee.mBuffers) { inPtr in
                withUnsafeMutablePointer(to: &outOutput.pointee.mBuffers) { outPtr in
                    for i in 0..<min(nIn, nOut) {
                        let src = (inPtr  + i).pointee
                        let dst = (outPtr + i).pointee
                        guard let srcData = src.mData, let dstData = dst.mData else { continue }
                        let count = Int(min(src.mDataByteSize, dst.mDataByteSize)) / MemoryLayout<Float32>.size
                        let srcF = srcData.bindMemory(to: Float32.self, capacity: count)
                        let dstF = dstData.bindMemory(to: Float32.self, capacity: count)
                        for j in 0..<count { dstF[j] = srcF[j] * gain }
                    }
                }
            }
            return noErr
        }

        status = AudioDeviceCreateIOProcID(aggregateDeviceID, ioProc, rawState, &ioProcID)
        guard status == noErr else { throw TapError.createIOProc(status) }

        status = AudioDeviceStart(aggregateDeviceID, ioProcID)
        guard status == noErr else { throw TapError.start(status) }
    }

    deinit {
        if let proc = ioProcID {
            AudioDeviceStop(aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapObjectID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapObjectID)
        }
        statePtr.deinitialize(count: 1)
        statePtr.deallocate()
    }

    // MARK: - Helpers

    private func readStringProperty(_ objectID: AudioObjectID,
                                    selector: AudioObjectPropertySelector) throws -> String {
        var addr = AudioObjectPropertyAddress(mSelector: selector,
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

    // MARK: - Errors

    enum TapError: LocalizedError {
        case createTap(OSStatus)
        case noUID(AudioObjectPropertySelector)
        case createAggregate(OSStatus)
        case createIOProc(OSStatus)
        case start(OSStatus)

        var errorDescription: String? {
            switch self {
            case .createTap(let s):      return "AudioHardwareCreateProcessTap: \(s)"
            case .noUID(let sel):        return "Could not read UID (selector \(sel))"
            case .createAggregate(let s): return "AudioHardwareCreateAggregateDevice: \(s)"
            case .createIOProc(let s):   return "AudioDeviceCreateIOProcID: \(s)"
            case .start(let s):          return "AudioDeviceStart: \(s)"
            }
        }
    }
}
