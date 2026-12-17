# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

**Quash** — macOS SwiftUI app that re-encodes video to HEVC (H.265) at a user-specified target file size, using VideoToolbox + AVFoundation hardware encoding. Sandboxed app with a Finder Quick Action extension.

Minimum: macOS 14, Xcode 15+. Bundle ID: `HunterCamora.Quash.H265Encoder`.

> Note: `Quash.xcodeproj` still carries the legacy `productName = Contrictor` for the main app target and tests — that is the underlying target name in the pbxproj even though display names are `Quash` / `QuashTests` / `QuashUITests`. Don't "fix" this without updating the pbxproj's product references too.

## Build / Run / Test

The project is an Xcode project, not SwiftPM. There is no `Package.swift` (the README claims one but it's stale).

```bash
# Build the app (Debug)
xcodebuild -project Quash.xcodeproj -scheme Quash -configuration Debug build

# Run unit tests
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' test

# Run a single test
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' \
    test -only-testing:QuashTests/QuashTests/<methodName>

# Build the Finder Quick Action extension
xcodebuild -project Quash.xcodeproj -scheme QuashAction -configuration Debug build
```

Day-to-day development happens in Xcode (`⌘R` to run, `⌘U` to test). The unit/UI test files are placeholder stubs — there is no real test suite to extend yet.

## Architecture

Three top-level Swift modules, each with a distinct role:

### 1. Main app (`Quash/`) — UI + encoder

- **`H265EncoderApp.swift`** — `@main` SwiftUI entry. Registers the `quash://` URL scheme so the Finder extension can hand off file URLs. `AppDelegate` cleans up `quash_tmp_best.mp4` in `temporaryDirectory` on launch/terminate (oscillation-recovery temp file owned by the encoder).
- **`AppState`** (in `H265EncoderApp.swift`) — `@MainActor ObservableObject` that decodes incoming `quash://open?url=…` URLs into `pendingURLs`. `ContentView` observes this and auto-loads the first file when idle.
- **`ContentView.swift`** — entire SwiftUI surface (drop zone, settings card, progress, result). Owns a `@StateObject VideoEncoder`. Drag-and-drop and `.fileImporter` both funnel through `handleDroppedURL`.
- **`VideoEncoder.swift`** — the encoding engine. See "Encoder pipeline" below.
- **`Encodersupport.swift`** — `enum EncoderSupport` namespace for `nonisolated` helpers: logger, the one-time `hardwareHEVCAvailable` probe, `fileSize`, and `copyFile` (APFS `clonefile(2)` first, chunked copy with progress as fallback — all internal file copies go through it). Wrapped in a caseless enum so these stay nonisolated under the target's default `MainActor` isolation. Also defines `CancelFlag`, a lock-backed `Sendable` box polled across actor boundaries.
- **`ActionRequestHandler.swift`** — handler for a Finder Action extension target embedded in the main app. Builds a `quash://open?url=…` URL from selected files and opens it via `NSWorkspace`. (See note below — there are two extension code paths.)
- **`ViewController.swift`** — empty AppKit stub, unused by the SwiftUI app.

### 2. Finder Quick Action extension (`QuashAction/`)

A separate extension target. `ActionViewController.swift` is currently a **boilerplate stub** that handles text, not files — the real handoff logic lives in `Quash/ActionRequestHandler.swift`. Treat the QuashAction target's view controller as scaffolding to be replaced; the working contract is "extension launches `quash://open?url=…` URLs, main app's `AppState.handleIncomingURL` parses them."

### 3. Tests

`QuashTests` and `QuashUITests` contain the Xcode-generated stubs only. No real coverage today.

## Encoder pipeline (the heart of the app)

`VideoEncoder` is a `@MainActor ObservableObject` that publishes `progress` and `state` (`.idle | .probing | .encoding | .done(EncodingResult)`). All actual work runs in a detached `Task` calling `nonisolated encodeBody`, which writes back to the main actor via fire-and-forget `Task { @MainActor [weak self] in … }`.

**Sizing model.** Target file size → `effectiveBytes = targetMB·10⁶ − containerOverhead`. `containerOverheadBytes` estimates the MP4 atoms (`stsz`/`stco`/`stss`/fixed) per duration/fps/audio. Audio is allocated up to 20% of the budget (snapped to 64/96/128/160 kbps AAC) and is **never dropped**; throws `targetTooSmallForAudio` / `targetTooSmallForContainer` if the budget can't hold them.

**Single lever.** The encoder uses `kVTCompressionPropertyKey_Quality` (VBR `q ∈ [0,1]`) only. `AverageBitRate` was deliberately removed because Apple's HW HEVC encoder treats it as a hard ceiling that overrides Quality, breaking monotonicity of the q→size mapping. **Don't add it back as a "hint".**

**Convergence loop.** A round-based Regula Falsi loop hunts for the q that produces a file ≤ `hardCap` and ≥ `softFloor` (90% of effective). Each round dispatches `hwSlots` parallel passes via `withThrowingTaskGroup`; the bracket `[bracketLoQ, bracketHiQ]` is tightened from observed sizes. Phase progression drops resolution `1.0 → 0.5 → 0.25 → 0.125` only when `allowResolutionReduce` is on **and** the target is provably unreachable at the current resolution.

Key invariants — break these and convergence regresses:
- Pass 1 of a fresh encode uses `initialQ` (computed from compression ratio), not the RF formula. RF anchored against the virtual hi-bracket (`sourceSizeEstimate`) drags the first probe far too low.
- `bracketHiVirtual` flag tracks whether the hi side is still the virtual seed `(1.0, sourceSizeEstimate)` or a real overshoot. It gates Illinois on the hi side, log-space interpolation, the resolution-drop trigger, and the "source smaller than target" exit. Resolution drops and phase-exhaustion exits **only** fire when `bracketHiVirtual == true`.
- For wide brackets with two real measurements, t-formula uses **log-size space** (`t = (log(cap) − log(loSize)) / (log(hiSize) − log(loSize))`) because HEVC q→size is approximately exponential — linear interpolation systematically undershoots a convex curve.
- When `bracketHiVirtual && loStuckCount ≥ 2`, the next probe **bisects toward q=1.0** instead of doing RF, to force a real hi measurement quickly.
- Source-smaller-than-target degenerate case: if hi is still virtual after a fully-undershoot round and `bracketLoQ ≥ 0.90`, accept the best undershoot and exit.

**Early abort.** Inside each pipeline pass, every 100 frames it checks (a) on-disk bytes already > `hardCap`, or (b) projected final size > 2·`hardCap` once `encodedFraction ≥ 0.40`. The 40%/2× thresholds are intentionally conservative — earlier/tighter values caused false aborts on high-complexity opening segments. `runPipeline` returns `PipelineOutcome.abortedEarly(frames:bytes:)` and the round projects the full size from it so the bracket still gets a measurement.

**Pump loop subtlety.** `runPipeline`'s read/write pump must `Task.sleep` whenever no I/O happened that iteration. The original "sleep when no track is ready" condition was buggy in two ways (no-audio asset and post-audio-drain), causing all CPU cores to hot-spin and starve the shared HW encoder; with N parallel passes this collapsed fps from 60 to 10. The current `didWork` flag fixes this — preserve it.

**Hardware slot count.** `VideoEncoder.encode(config:hwSlots:)` takes a slot count from the caller. Counting via `VTCompressionSessionCreate` overcounts because VT time-shares one VEE; use chip-family detection (`sysctlbyname("machdep.cpu.brand_string")` → base/Pro=1, Max=2, Ultra=4) when computing this.

**Sandbox + output writes.** `com.apple.security.files.user-selected.read-write` covers selected files but **not** creating sibling files in the same directory. Writing the final output requires a directory-level security-scoped bookmark obtained via `NSOpenPanel` (folder picker, not file picker), persisted in `UserDefaults`, and `startAccessingSecurityScopedResource()`-bracketed around the write. `startAccessingSecurityScopedResource` on a non-existent output URL is a no-op.

## Concurrency notes

- `VideoEncoder` is `@MainActor` for `@Published` updates only. The entire encode runs `nonisolated` to avoid blocking the UI.
- `CancelFlag` is a lock-backed mutable reference box — used because true Swift concurrency primitives don't fit the cross-actor "poke a bool" pattern the pipeline needs. Don't replace with actors casually; a hop-per-poll on the inner pump would tank performance.
- When canceling a running encode, `cancelFlag.cancelled = true` is read on the next pump iteration. The encoder may still have a `bestUndershootURL` in temp; if so it's copied to `outputURL` and reported as `.cancelledWithResult`. `cancel()` only sets the flag — it must not set `state`; `BatchQueue` keeps the job (and its output-directory security scope) alive until the encoder publishes its own final `.done`, otherwise the post-cancel save loses sandbox access.
