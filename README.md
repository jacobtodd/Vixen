# Vixen

A per-app volume mixer for macOS, inspired by the Windows Volume Mixer.

![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-blue)
![Swift](https://img.shields.io/badge/Swift-5.9-orange)

## Features

- System output volume control
- Per-app volume sliders for every process currently producing audio
- Mute toggle per app
- Detects subprocesses (Chrome renderers, Electron helpers, etc.)
- Live updates as apps start and stop audio

## Requirements

- macOS 14.2 or later
- **Screen Recording permission** — required for process audio taps (Privacy & Security → Screen Recording)

## How it works

Vixen uses `CATapDescription` and `AudioHardwareCreateProcessTap` (CoreAudio, macOS 14.2+) to intercept each app's audio stream. When a tap is active, the source process is muted and Vixen replays the audio through a `AudioDeviceIOProc` callback on an aggregate device, scaling each sample by the slider's gain value in real time.

## Building

Open `Vixen.xcodeproj` in Xcode 15+ and run. No dependencies.

On first launch, macOS will prompt for Screen Recording permission. Grant it and relaunch if audio control doesn't work immediately.

## Project structure

```
Vixen/
├── VixenApp.swift          — App entry point
├── ContentView.swift       — Horizontal mixer layout
├── MixerChannelView.swift  — Per-app channel strip (slider, mute, icon)
├── AudioManager.swift      — Process enumeration + tap lifecycle
└── ProcessAudioTap.swift   — CoreAudio tap + aggregate device + IO proc
```
