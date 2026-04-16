# Vixen — Claude Context

## What this is
A macOS volume mixer app (like Windows Volume Mixer) with a horizontal scroll layout showing per-app vertical volume sliders. Built with SwiftUI + CoreAudio. Minimum macOS 14.2.

---

## Architecture

### Files
| File | Role |
|---|---|
| `VixenApp.swift` | `@main` entry, single `WindowGroup`, hidden title bar |
| `ContentView.swift` | Horizontal scroll layout, System channel + per-app channels |
| `MixerChannelView.swift` | Single channel strip: icon, name, vertical slider, mute button, tapDiag overlay |
| `AudioManager.swift` | `@MainActor ObservableObject` — system volume + per-process tap lifecycle |
| `ProcessAudioTap.swift` | One tap per audio process — AVAudioEngine approach for volume control |

### Per-app volume flow (current approach — AVAudioEngine)
```
Process audio
  → AudioHardwareCreateProcessTap (.mutedWhenTapped)
  → kAudioTapPropertyUID
  → AudioHardwareCreateAggregateDevice (tap input + default output sub-device)
  → AVAudioEngine with I/O set to aggregate via kAudioOutputUnitProperty_CurrentDevice
      inputNode ──▶ AVAudioMixerNode (outputVolume = gain) ──▶ outputNode ──▶ speakers
```

### Why aggregate needs output sub-device
AVAudioEngine's IO unit fails with `kAudioUnitErr_FailedInitialization (-10875)` if the aggregate has no output sub-device.

### Why we filter taps to isTappable processes
Creating taps on system audio daemons (coreaudiod, etc.) with `.mutedWhenTapped` silences ALL system audio. Only tap processes where `NSRunningApplication` is non-nil (GUI apps) OR where `iconForName()` resolves to a known parent app (catches Chrome/Electron renderers).

### Why we filter to isRunningOutput == 1
Creating 20+ AVAudioEngine instances — one per idle process — causes CoreAudio resource conflicts. The engine starts then immediately stops (`engine.isRunning == false`). Only create taps for processes actively producing audio output.

---

## Required permissions

### Screen Recording
`kAudioHardwarePropertyProcessObjectList` and `AudioHardwareCreateProcessTap` require Screen Recording (Privacy & Security → Screen Recording). Without it:
- Tap creation SUCCEEDS (no error returned)
- `.mutedWhenTapped` / `.muted` silently have NO effect
- Tap buffer is correctly sized with valid pointer but contains **all zeros**

Requested at launch via `CGRequestScreenCaptureAccess()`.

### Microphone
`AVAudioEngine.inputNode` is silently disabled without microphone permission, even when using a custom aggregate device (not the physical mic). Symptoms: engine starts and stays running, device ID reads back correctly, but `installTap` callback never fires (calls = 0).

Requested at launch via `AVCaptureDevice.requestAccess(for: .audio)`.
`NSMicrophoneUsageDescription` is set in Info.plist.

---

## Exhaustive debugging log (Session 2)

### What we learned about CATapDescription taps + raw IO proc

**Raw IO proc approach does NOT work for reading tap audio.**

We confirmed this conclusively:
- IO proc fires at the correct rate ✓
- Aggregate provides `in:1 out:1` (one input buffer, one output buffer) ✓  
- Input buffer has `ch:2` (stereo), valid pointer, non-zero `mDataByteSize` ✓
- `kAudioProcessPropertyIsRunningOutput = 1` for VLC while playing ✓
- BUT: max absolute value of first 256 samples = **0.0000** with `.unmuted`, `.mutedWhenTapped`, and `.muted`

**Root cause:** `CATapDescription` taps do not deliver audio through the raw IO proc's `inInputData` buffers. The buffer slot exists (correct format, correct size) but is never populated. Tap audio is only accessible through the AudioUnit render path used internally by `AVAudioEngine`.

### What .mutedWhenTapped actually does
- **Does** silence the source process in the system output (confirmed — VLC/Chrome audio stops)
- **Does NOT** populate the IO proc's `inInputData` with the captured audio (always zeros)
- When the IO proc writes zeros to `outOutputData`, the source is muted with nothing re-routed → silence

### AVAudioEngine approach — current state

The engine approach is structurally correct but the `inputNode` tap callback (`calls:0`) suggests it's not yet receiving audio. We believe microphone permission is the remaining blocker.

**Last known diagnostic state (end of session):**
- `eng:on` — engine stays alive ✓
- `dev:ok` — `kAudioOutputUnitProperty_CurrentDevice` reads back as aggregate ID ✓
- `calls:0` — mixer tap callback never fires ✗
- `max:0.000` — no audio flowing ✗
- `running:1` — VLC confirmed producing audio ✓
- Microphone permission request **added this session** but not yet tested

**The one untested step:** We added `AVCaptureDevice.requestAccess(for: .audio)` at launch but ended the session before testing whether granting mic permission unblocks `inputNode`. This is the first thing to verify next session.

---

## What was tried and failed

| Approach | Failure |
|---|---|
| `kAudioDevicePropertyVolumeScalar` on process audio objects | Property exists but returns 0; not settable |
| Raw IO proc reading `inInputData` | Buffer exists with correct format/size but always zeros — tap audio not delivered this way |
| AVAudioEngine with tap-only aggregate (no output sub-device) | `kAudioUnitErr_FailedInitialization (-10875)` |
| Tapping ALL processes from `kAudioHardwarePropertyProcessObjectList` | Taps system audio daemons → mutes all system audio |
| Creating one engine per process (all processes) | 20+ engines with same output sub-device → CoreAudio conflict → `engine.isRunning = false` |
| `AUAudioUnit.deviceID` setter | Compile error — get-only property in this SDK; use `AudioUnitSetProperty(kAudioOutputUnitProperty_CurrentDevice)` instead |
| `CATapMuteBehavior.unmutedWhenTapped` | Doesn't exist in SDK; values are `.unmuted` (0), `.muted` (1), `.mutedWhenTapped` (2) |

---

## Current state (end of Session 2)

- [x] System volume slider works
- [x] Process detection works including subprocesses via `proc_name()` fallback
- [x] `AudioHardwareCreateProcessTap` succeeds
- [x] `.mutedWhenTapped` correctly silences source processes
- [x] `kAudioProcessPropertyIsRunningOutput` filter — only tap active processes
- [x] `isTappable` filter — prevents tapping system audio daemons
- [x] AVAudioEngine approach: engine starts, stays running, device set to aggregate
- [x] Microphone permission request added (not yet confirmed working)
- [ ] **`inputNode` tap callback still fires 0 times** — suspect mic permission; not yet tested post-grant
- [ ] Volume slider / mute end-to-end not yet confirmed
- [ ] Diagnostic overlays still in UI (tapDiag grey text under channel names)

---

## TODOs for next session

### Immediate (unblock the core feature)
1. **Confirm mic permission fixes inputNode** — launch Vixen, grant microphone when prompted, check if `calls:` increments and `max:` goes non-zero on VLC channel
2. **If calls > 0 and max > 0** — test mute button; VLC should go silent. Test volume slider at 50%.
3. **If still calls = 0 after mic permission** — the `kAudioOutputUnitProperty_CurrentDevice` approach may not be wiring `inputNode` to the aggregate. Next step: try `AVAudioEngine` using a different device-setting technique, OR consider a `AVAudioSourceNode`-based approach that bypasses `inputNode` entirely.

### Once core works
4. **Remove diagnostic overlays** — strip `tapDiag` from `AudioProcess`, `MixerChannelView`, `ContentView`, `AudioManager`; remove diag fields from `ProcessAudioTap`
5. **Handle app goes idle** — when a tapped process stops outputting (`isRunningOutput = 0`), stop/teardown the engine to free resources; recreate when it starts again
6. **Handle default output device change** — if user switches to AirPods mid-session, the aggregate's output sub-device UID is stale. Need to listen for `kAudioHardwarePropertyDefaultOutputDevice` changes and rebuild taps.
7. **Group Chrome subprocesses** — multiple "Google Chrome Helper" channels should merge into one Chrome channel with a combined slider
8. **Persist volumes** — save per-bundle-ID volume in `UserDefaults`
9. **App icon** — design and add to `Assets.xcassets/AppIcon.appiconset`
10. **Onboarding screen** — if Screen Recording or Microphone permission not granted, show a proper permissions screen instead of broken/empty channels

---

## Key CoreAudio / AVFoundation APIs

```swift
// Process enumeration
kAudioHardwarePropertyProcessObjectList     // all audio process objects
kAudioProcessPropertyPID                    // PID for a process object
kAudioProcessPropertyIsRunningOutput        // UInt32 — 1 if actively outputting

// Tap creation
AudioHardwareCreateProcessTap()            // macOS 14.2+
AudioHardwareDestroyProcessTap()
kAudioTapPropertyUID                       // UID string of created tap
CATapDescription(stereoMixdownOfProcesses:) // init with [AUAudioObjectID]
CATapMuteBehavior: .unmuted=0 .muted=1 .mutedWhenTapped=2

// Aggregate device
AudioHardwareCreateAggregateDevice()
AudioHardwareDestroyAggregateDevice()
kAudioAggregateDeviceTapListKey            // [[kAudioSubTapUIDKey: tapUID]]
kAudioAggregateDeviceSubDeviceListKey      // [[kAudioSubDeviceUIDKey: outUID]]
kAudioAggregateDeviceMasterSubDeviceKey    // output device UID (clock source)
kAudioAggregateDeviceIsPrivateKey          // 1 = not visible in Sound prefs

// AVAudioEngine device wiring
kAudioOutputUnitProperty_CurrentDevice     // set on engine.inputNode.audioUnit!
                                           // BEFORE engine.start()
// NOTE: AUAudioUnit.deviceID is get-only in current SDK — use AudioUnitSetProperty

// Permissions
CGRequestScreenCaptureAccess()             // Screen Recording
AVCaptureDevice.requestAccess(for: .audio) // Microphone (needed for inputNode)
```
