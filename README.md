# Audio Router

Native macOS per-app audio router built in Swift 6 and C11 using Apple's Core Audio Process Tap API. Assign any running app or browser to any connected output device without virtual kernel audio drivers or third-party loopback extensions.

## How It Works

Each configured route creates a private Core Audio Process Tap (`AudioHardwareCreateProcessTap`) with `.mutedWhenTapped`, pairs it with the chosen output device inside a private Core Audio aggregate device with max-quality drift compensation, and bridges the tap input stream to the output device through a lock-free C11 IOProc callback (`Sources/audioCore.c`).

Before starting audio playback, `RouteEngine` verifies that both streams run 32-bit float Linear PCM at matching nominal sample rates and skips hardware input channels (`inputStart = hardwareInputs`). If a device disconnects or sample rates diverge, routing stops cleanly to avoid distorted audio.

## Features

- **Dynamic per-app routes:** Add or remove routes for any running audio process or preset browser/media app and pair each with any Core Audio output device or `System Default`.
- **Zero virtual audio drivers:** Uses native macOS 14.2+ Core Audio Process Taps and private aggregate devices cleaned up automatically on stop or exit.
- **Lock-free real-time C11 callback:** Copies interleaved stereo, planar stereo, or mono mixdown buffers with zero heap allocation on the audio thread and relaxed atomic counters for frames, callbacks, peak amplitude, and invalid buffers.
- **Menu bar persistence and CLI inspection:** Closing the window keeps routing active in the menu bar. Pass `--list` to inspect live Core Audio output devices and audio processes from the terminal, or `--start` to begin routing on launch.
- **Local-only:** Audio stays on the Mac. Nothing is recorded, logged, or uploaded.

## Requirements

- macOS 14.2+ on Apple Silicon (Swift 6 toolchain / Xcode Command Line Tools)
- System Audio Recording permission granted in **System Settings > Privacy & Security > Screen & System Audio Recording** on first launch

## Build and Test

Run the C11 audio-core unit tests:

```sh
xcrun clang -ISources -O2 -fblocks -std=c11 Sources/audioCore.c Tests/audioCoreTest.c \
  -framework CoreAudio -framework AudioToolbox -o /tmp/audioCoreTest
/tmp/audioCoreTest
```

Build and ad-hoc sign `build/AudioRouter.app`:

```sh
./build.sh
open build/AudioRouter.app
```

Inspect available devices and audio processes from the command line:

```sh
./build/AudioRouter.app/Contents/MacOS/AudioRouter --list
```

## Layout

| Path | Role |
| --- | --- |
| `Sources/audioCore.h`, `Sources/audioCore.c` | Lock-free C11 IOProc buffer router, atomic telemetry meter, and `proc_pidpath` helper |
| `Sources/audioRouter.swift` | Swift 6 AppKit UI, Core Audio device/process discovery, private aggregate lifecycle, and menu bar controller |
| `Tests/audioCoreTest.c` | C unit tests for stereo passthrough, zero-tail clearing, planar/mono mapping, hardware-input exclusion, and null-buffer silence |
| `build.sh`, `Info.plist` | Single-command `clang` + `swiftc` + ad-hoc `codesign` app bundle builder |

## License

MIT. See [LICENSE](LICENSE).
