import Foundation
import CoreAudio
import AVFoundation
import AppKit
import ScreenCaptureKit
import Darwin

struct AudioProcess: Identifiable {
    let id: AudioObjectID
    let pid: pid_t
    let name: String
    let icon: NSImage?
    var volume: Float   // 0.0 – 1.0, UI model value
    var isMuted: Bool
    var tapError: String?         // Non-nil when the audio tap failed to start
    var tapDiag:  String? = nil  // Live IO proc stats for debugging
}

@MainActor
final class AudioManager: ObservableObject {
    @Published var processes: [AudioProcess] = []
    @Published var systemVolume: Float = 1.0
    @Published var systemMuted: Bool = false

    /// Live tap objects keyed by process AudioObjectID.
    private var taps: [AudioObjectID: ProcessAudioTap] = [:]

    private var refreshTimer: Timer?
    private var defaultDeviceID: AudioDeviceID = kAudioObjectUnknown

    init() {
        defaultDeviceID = fetchDefaultOutputDevice()
        systemVolume = fetchDeviceVolume(defaultDeviceID)
        systemMuted = fetchDeviceMuted(defaultDeviceID)
        // Process audio taps require Screen Recording permission (same TCC gate as screen capture).
        // Microphone alone is not sufficient.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
                // Give the user a moment to respond, then continue.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            self.processes = self.fetchAudioProcesses()
            self.startPolling()
        }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    // MARK: - System Volume

    func setSystemVolume(_ value: Float) {
        systemVolume = value
        var vol = Float32(value)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(defaultDeviceID, &address, 0, nil,
                                   UInt32(MemoryLayout<Float32>.size), &vol)
    }

    func setSystemMuted(_ muted: Bool) {
        systemMuted = muted
        var value = UInt32(muted ? 1 : 0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(defaultDeviceID, &address, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &value)
    }

    // MARK: - Per-Process Volume

    func setVolume(_ value: Float, for processID: AudioObjectID) {
        guard let index = processes.firstIndex(where: { $0.id == processID }) else { return }
        processes[index].volume = value
        taps[processID]?.volume = value
    }

    func setMuted(_ muted: Bool, for processID: AudioObjectID) {
        guard let index = processes.firstIndex(where: { $0.id == processID }) else { return }
        processes[index].isMuted = muted
        taps[processID]?.setMuted(muted)
    }

    // MARK: - Private helpers

    private func startPolling() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.systemVolume = self.fetchDeviceVolume(self.defaultDeviceID)
                self.systemMuted = self.fetchDeviceMuted(self.defaultDeviceID)
                let fresh = self.fetchAudioProcesses()

                // Remove taps for processes that stopped.
                let activeIDs = Set(fresh.map { $0.id })
                for id in self.taps.keys where !activeIDs.contains(id) {
                    self.taps.removeValue(forKey: id)
                }

                // Preserve user-adjusted volumes; refresh diagnostic info.
                self.processes = fresh.map { new in
                    if var existing = self.processes.first(where: { $0.id == new.id }) {
                        existing.tapDiag = self.taps[new.id]?.diagnosticInfo
                        return existing
                    }
                    return new
                }
            }
        }
    }

    private func fetchDefaultOutputDevice() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                   &address, 0, nil, &size, &deviceID)
        return deviceID
    }

    private func fetchDeviceVolume(_ deviceID: AudioDeviceID) -> Float {
        var volume = Float32(1.0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Float32>.size)
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        return volume
    }

    private func fetchDeviceMuted(_ deviceID: AudioDeviceID) -> Bool {
        var muted = UInt32(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        return muted != 0
    }

    private func fetchAudioProcesses() -> [AudioProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(0)
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &objectIDs
        ) == noErr else { return [] }

        return objectIDs.compactMap { makeProcess(from: $0) }
    }

    private func makeProcess(from objectID: AudioObjectID) -> AudioProcess? {
        var pidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid = pid_t(0)
        var pidSize = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
              pid > 0 else { return nil }

        // Use NSRunningApplication for proper app name/icon; fall back to
        // proc_name for subprocesses (e.g. Chrome Helper, renderer workers).
        let app  = NSRunningApplication(processIdentifier: pid)
        let name = app?.localizedName ?? kernelProcessName(pid) ?? "PID \(pid)"
        let icon = app?.icon ?? iconForName(name)

        // Create a tap for this process if we don't have one yet.
        var tapError: String? = nil
        if taps[objectID] == nil {
            do {
                taps[objectID] = try ProcessAudioTap(processObjectID: objectID, name: name)
            } catch {
                tapError = error.localizedDescription
                print("Vixen: tap failed for \(name): \(tapError!)")
            }
        }

        return AudioProcess(
            id: objectID,
            pid: pid,
            name: name,
            icon: icon,
            volume: 1.0,
            isMuted: false,
            tapError: tapError
        )
    }

    /// Kernel-level process name via proc_name (works for sandboxed subprocesses).
    private func kernelProcessName(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// Best-effort icon lookup for a process name that has no NSRunningApplication.
    private func iconForName(_ name: String) -> NSImage? {
        // Try to find a running app whose name contains the subprocess name root.
        let root = name.components(separatedBy: " Helper").first ?? name
        return NSWorkspace.shared.runningApplications
            .first { $0.localizedName?.contains(root) == true }?
            .icon
    }
}
