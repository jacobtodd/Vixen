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
| `MixerChannelView.swift` | Single channel strip: icon, name, vertical slider, mute button |
| `AudioManager.swift` | `@MainActor ObservableObject` — system volume + per-process tap lifecycle |
| `ProcessAudioTap.swift` | One tap per audio process — CoreAudio HAL IO proc for volume control |

### Per-app volume flow
```
Process audio
  → AudioHardwareCreateProcessTap (.mutedWhenTapped)
  → kAudioTapPropertyUID
  → AudioHardwareCreateAggregateDevice (tap input + default output sub-device)
  → AudioDeviceCreateIOProcID callback
      reads inInputData (tap audio)
      multiplies by statePtr.pointee.volume (Float, RT-safe raw pointer)
      writes to outOutputData (system output)
```

### Why the aggregate device needs an output sub-device
The IO proc must have both input (tap) and output (system device) in the aggregate. A tap-only aggregate causes `kAudioUnitErr_FailedInitialization (-10875)` if you try to use it with AVAudioEngine, and the IO proc won't fire otherwise.

### Why we use `proc_name()` fallback
Chrome (and many Electron apps) route audio through renderer subprocesses — e.g. `Google Chrome Helper (Renderer)`. `NSRunningApplication(processIdentifier:)` returns `nil` for these. Without the `proc_name()` fallback, we'd only tap the main browser process which produces no audio, and volume control would do nothing.

### RT-safe volume
`ProcessAudioTap` stores volume/muted in `UnsafeMutablePointer<State>` (a raw C struct). The IO callback reads this pointer directly — no Swift ARC, no locks, no allocations on the audio thread.

---

## Required permission
**Screen Recording** (Privacy & Security → Screen Recording). Process audio taps fall under the same TCC gate as screen capture — NOT microphone. Without it, `AudioHardwareCreateProcessTap` succeeds but `.muted`/`.mutedWhenTapped` silently has no effect.

Permission is requested at launch via `CGRequestScreenCaptureAccess()`. After granting, a relaunch may be required.

---

## What was tried and failed

| Approach | Failure |
|---|---|
| `kAudioDevicePropertyVolumeScalar` on process audio objects | Property exists but returns 0; not settable — process objects aren't devices |
| `AVAudioEngine` with tap-only aggregate as input | `kAudioUnitErr_FailedInitialization (-10875)` — IO unit can't init without output sub-device |
| Tapping only processes with valid `NSRunningApplication` | Misses Chrome/Electron renderer subprocesses — the actual audio source |
| Requesting microphone permission | Wrong TCC gate — tap muting silently does nothing |

---

## Current state (as of last session)

- [x] System volume slider works (reads/writes `kAudioDevicePropertyVolumeScalar` on default output device)
- [x] Process detection works including subprocesses via `proc_name()` fallback
- [x] `AudioHardwareCreateProcessTap` succeeds with screen recording permission
- [x] Aggregate device + IO proc fires (confirmed via `ioProcCalls` counter)
- [x] `.muted` behavior confirmed working (muted everything on launch)
- [ ] **Volume slider end-to-end not yet confirmed** — switched from `.muted` to `.mutedWhenTapped` just before uploading to GitHub; needs testing next session
- [ ] Diagnostic overlays still in UI (tapDiag grey text under app names)

---

## TODOs for next session

1. **Confirm slider works** — test `.mutedWhenTapped` + IO proc volume scaling with Chrome/Zoom
2. **Remove diagnostics** — strip `tapDiag` field from `AudioProcess`, `MixerChannelView`, `ContentView`, and `AudioManager`; remove `ioProcCalls`/`lastNIn`/`lastNOut` from `ProcessAudioTap.State`
3. **Group subprocesses** — multiple Chrome helpers show as separate channels; should group under parent app with a single combined slider
4. **Filter to active output only** — add `kAudioProcessPropertyIsRunningOutput` check so only audio-producing processes appear
5. **Persist volumes** — save per-bundle-ID volume levels in `UserDefaults`
6. **App icon** — design and add to `Assets.xcassets/AppIcon.appiconset`
7. **Animations** — channels appearing/disappearing should animate in/out
8. **Edge case: permission not granted** — show a proper "Grant Screen Recording access" onboarding screen instead of broken channels

---

## Key CoreAudio constants used
```swift
kAudioHardwarePropertyProcessObjectList   // enumerate audio processes
kAudioProcessPropertyPID                  // PID for a process audio object
kAudioTapPropertyUID                      // UID string of a created tap
kAudioAggregateDeviceTapListKey           // embed tap in aggregate device
kAudioSubTapUIDKey                        // tap UID entry in tap list
kAudioAggregateDeviceSubDeviceListKey     // sub-devices (output device)
kAudioSubDeviceUIDKey                     // UID entry for sub-device
kAudioAggregateDeviceMasterSubDeviceKey   // which sub-device clocks the aggregate
AudioHardwareCreateProcessTap()           // macos(14.2)
AudioHardwareDestroyProcessTap()          // macos(14.2)
AudioHardwareCreateAggregateDevice()
AudioHardwareDestroyAggregateDevice()
AudioDeviceCreateIOProcID()
AudioDeviceStart() / AudioDeviceStop()
AudioDeviceDestroyIOProcID()
```
