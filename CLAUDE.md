# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run

Open `Quash.xcodeproj` in Xcode and press ⌘R. There is no CLI build requirement.

```bash
# Build from command line
xcodebuild -scheme Quash -configuration Debug build

# Run tests
xcodebuild -scheme QuashTests -configuration Debug test
```

The test suite is in `QuashTests/QuashTests.swift` and uses Swift Testing (`@Test`). Tests are currently stubs — the main target to test is `VideoEncoder.swift`.

## Architecture

Quash encodes video files to a user-specified file size using HEVC (H.265) via AVFoundation and VideoToolbox. The core challenge is that VBR encoding doesn't give exact sizes, so the app runs multiple encode passes using **Regula Falsi (Illinois variant)** to converge `qualityQ ∈ [0.10, 0.95]` onto the target byte count.

### Pass loop (`VideoEncoder._encodeBody`)

Each encode iterates:
1. Run `runPipeline(params:)` at a given `qualityQ` and resolution scale
2. Measure actual output size
3. Update a lo/hi bracket (Regula Falsi) and interpolate the next `q`
4. Exit when size is within `softFloor` (95%) and `hardCap` (100%) of target, or when bracket converges below 0.008 width, or after 8 passes

The encoder writes to a local temp file (`quash_work_<UUID>.mp4`) regardless of the user's chosen destination (avoids slow I/O to network drives), then copies to the real output at the end.

**Best undershoot** is saved to `quash_tmp_best_<UUID>.mp4` during the loop and restored as the final output if the last pass overshoots.

### Key files

- **`VideoEncoder.swift`** — The encoding engine. `@MainActor` class; actual work runs `nonisolated` via `Task.detached`. `PipelineParams` is the immutable input to each pass. `CancelFlag` and `AbortInfo` use `OSAllocatedUnfairLock` for thread safety.
- **`BatchQueue.swift`** — Manages a queue of `QueueItem`s, detects max concurrent HW encode sessions via `VTCompressionSessionCreate` probing, and owns one `VideoEncoder` per active encode.
- **`Encodersupport.swift`** — `QuashLog` (wraps `os.Logger` + in-app `LogStore`), `EncoderSupport` (file copy helpers), `CancelFlag`, `AbortInfo`.
- **`H265EncoderApp.swift`** — App entry, `AppDelegate` (temp file cleanup), `AppState` (handles `quash://open?url=...` URL scheme from the Finder Quick Action).
- **`ContentView.swift`** — All UI. Currently single-file workflow; `BatchQueue` integration is in progress.
- **`LogStore.swift` / `LogView.swift`** — In-app ring-buffer log (2000 entries max), displayed in a separate window (⌘⇧L).

### Finder Quick Action (`QuashAction` target)

A separate app extension target. The `ActionViewController.swift` stub is not yet wired to the main app — the real integration is the `quash://` URL scheme: the action opens the main app passing selected file URLs as query parameters. The activation rule is currently `TRUEPREDICATE` (accepts all file types) — needs updating before App Store submission.

### Concurrency model

- `VideoEncoder` is `@MainActor`; all encode work runs in `Task.detached(priority: .utility)`
- Progress updates hop back via `Task { @MainActor in ... }` fire-and-forget
- `LogStore.post` is `nonisolated static` and hops to `@MainActor` internally
- `CancelFlag` and `AbortInfo` are `Sendable` via `OSAllocatedUnfairLock`

### Temp file naming (important for concurrent encodes)

Both temp file paths include a UUID to avoid collisions when multiple encodes run simultaneously:
- Work file: `quash_work_<UUID>.mp4`
- Best undershoot: `quash_tmp_best_<UUID>.mp4`

`AppDelegate.cleanUpTempFiles()` sweeps the system temp directory for both prefixes on launch and quit.

## Sandbox & Entitlements

The app is sandboxed. Entitlements: `com.apple.security.files.user-selected.read-write` and `com.apple.security.device.accelerate.graphics`. No network entitlement — remote URLs in the `quash://` handler are rejected by the `isFileURL` guard in `AppState.handleIncomingURL`.
