# AGENTS.md

Guidance for AI coding agents (and humans) working in this repository. Read this before changing the encoder — several non-obvious invariants are documented here, and breaking them silently regresses convergence or performance.

## Project

**Quash** — macOS SwiftUI app that re-encodes video to HEVC (H.265) at a user-specified target file size, using VideoToolbox + AVFoundation hardware encoding. Sandboxed, with a Finder Quick Action extension (right-click videos → Quick Actions → Quash).

- Minimum macOS: 15.7. Requires Xcode 27 or later: the project uses the Xcode 27 `project.xcproj` format, and the code relies on Swift 6.2 features (default `MainActor` isolation, `nonisolated` types).
- Bundle IDs: `HunterCamera.Quash` (app), `HunterCamera.Quash.QuashAction` (extension).
- `DEVELOPMENT_TEAM` is intentionally empty in the project; set your own team locally and don't commit it.

> The targets are named `Quash` / `QuashTests` / `QuashUITests` / `QuashAction`, and the app module is `Quash` (`@testable import Quash`). The project was once called "Contrictor"; any reference to that name is a leftover.

## Build / Run / Test

Xcode project, not SwiftPM. The project file is `Quash.xcodeproj/project.xcproj`, a readable JSON-style file (trailing commas allowed) introduced in Xcode 27. There is no `project.pbxproj`. Edit `project.xcproj` directly or through Xcode; targets are referenced by name.

Source folders are synchronized folders: any file placed in `Quash/` becomes part of the app target (non-Swift files get copied into the bundle) unless it's listed under `membership-exceptions` in `project.xcproj`.

```bash
# Build the app (Debug)
xcodebuild -project Quash.xcodeproj -scheme Quash -configuration Debug build

# Run unit tests
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' test

# Run one suite or test (Swift Testing: suite type name / function name)
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' \
    test -only-testing:QuashTests/SizingTests

# Skip the slower end-to-end encode tests
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' \
    test -skip-testing:QuashTests/EncoderIntegrationTests

# Build the Finder Quick Action extension
xcodebuild -project Quash.xcodeproj -scheme QuashAction -configuration Debug build
```

### Tests

`QuashTests` uses Swift Testing (`import Testing`); write new tests the same way, not with XCTest. The tests run inside the app (the test host), so app types are reached with `@testable import Quash`. App types default to `MainActor` isolation but the test target doesn't, so mark suites that touch them `@MainActor`.

- `SizingTests`: container-overhead model, AAC budget snapping, even encode dimensions.
- `ModelTests`: `EncodingProgress` formatting, `EncoderError` messages.
- `EncoderSupportTests`: `fileSize` and `copyFile`, including that it clones on APFS (progress reported once, at 1.0).
- `AppAndQueueTests`: `quash://` parsing, files opened from outside the app (`AppDelegate.application(_:open:)`), and `BatchQueue` bookkeeping.
- `SizeSearchTests`: the size search against simulated encoders (exponential q→size, quantised to 0.02 steps). Includes a replay of a real logged encode, and safety/termination properties over a grid of curves, initial q values and slot counts.
- `EncoderIntegrationTests` (tag `integration`, serialized): real encodes of a generated 3-second clip (`TestMedia.makeClip`). They check that the output is HEVC and under the target with the hardware encoder required and with software forced, the too-small-target error, and the cancellation contract. The hardware test is skipped on Macs without a hardware HEVC encoder. They take a few seconds and use the hardware encoder.

When you change the search, add or extend a `SizeSearchTests` case first; they run in milliseconds.

`QuashUITests` holds Xcode's UI-test templates and isn't in the `Quash` scheme's test action.

## Architecture

### Main app (`Quash/`)

- **`H265EncoderApp.swift`** — `@main` SwiftUI entry, plus:
  - `AppDelegate` — owns `AppState`; receives files from the Quick Action, Open With and the Dock icon (movie document types in `Info.plist`), plus `quash://` URLs, in `application(_:open:)`, and reopens a window if none is showing. Requests notification permission; deletes orphaned `quash_tmp_best_*` / `quash_work_*` files in `temporaryDirectory` on launch and terminate.
  - `AppState` — `pendingURLs` (files opened from outside; `ContentView` adds them to its queue without starting) and decoding of `quash://open?url=…` URLs.
  - Both scenes use `.handlesExternalEvents(matching: [])`. Without it, SwiftUI opens a new main window (with its own empty queue) or the Log window for every opened file. The catch: a launch *to open files* (the Quick Action with Quash closed) then creates no window at all (`.defaultLaunchBehavior(.presented)` doesn't change that). So `QuashApp.body` registers `AppState.showMainWindow` from the app-level `openWindow`, and `application(_:open:)` uses it when no main window is showing. Don't move that registration into a view: with no window, no view ever appears. `application(_:open:)` also calls `NSApp.activate()`, because the extension can't activate Quash itself (Finder, not the extension, is frontmost).
  - `DockProgress` — Dock-tile progress bar. `EncodeNotifications` — user notifications.
- **`ContentView.swift`** — the whole main-window UI (drop zone, settings, queue). Owns a `@StateObject BatchQueue`. Drop, file importer, and URL-scheme input all go through `addURLs`. Also owns the output-directory permission flow (see "Sandbox" below). Its `#Preview`s (sample queue, dark appearance, focus parked off the text field) produce the README screenshots in `docs/screenshots/`; re-render them when the UI changes.
- **`BatchQueue.swift`** — `QueueItem` (per-file state) and `BatchQueue`, which runs files **one at a time**, creating a `VideoEncoder` per file. Each running file has a single `ActiveJob` (encoder, completion watcher, progress forwarding, security-scoped URLs) released in one place. Also detects the hardware slot count, drives `DockProgress`, and posts notifications.
- **`VideoEncoder.swift`** — the encoding engine. See "Encoder pipeline".
- **`Encodersupport.swift`** — `enum EncoderSupport` namespace of `nonisolated` helpers: the `QuashLog` logger, the one-time `hardwareHEVCAvailable` probe, `fileSize`, and `copyFile`. Also `CancelFlag`.
- **`LogStore.swift` / `LogView.swift`** — in-memory log ring buffer and the Log window (⌘⇧L). Everything logged via `EncoderSupport.log` goes to both `os.Logger` and this window.
- **`ViewController.swift` / `Base.lproj/Main.storyboard`** — unused AppKit template leftovers. The storyboard references `ViewController`, so remove both together if you remove them.

### Finder Quick Action extension (`QuashAction/`)

A no-UI action extension (`com.apple.services`, editor role, movies only, up to 100 at once) shown in Finder as **Quick Actions → Quash** and in the Preview pane. `ActionRequestHandler` collects the selected file URLs and opens them with the containing `Quash.app` via `NSWorkspace.open(_:withApplicationAt:)`. The app adds them to the queue; it doesn't start encoding.

**Never use the Editor role** (`NSExtensionServiceRoleTypeEditor`): Finder replaces the selected file with whatever an Editor action returns, and an early version that returned nothing deleted the user's video. The extension declares the Viewer role and finishes with `completeRequest(returningItems: nil)`; `QuickActionTests` checks the role in the built app. Test changes to the extension on copies of videos only.

Hand files over by **opening** them with the app, as Finder's Open With does: that is what grants the sandboxed app read access. Don't pass paths in a `quash://` URL; the app would receive names it isn't allowed to open. The extension must be signed to register; with your own team set, run the app once and, if Finder doesn't list it, enable it in System Settings → General → Login Items & Extensions → Finder.

## File sizes: never cached

Pass sizes drive the whole search, so `EncoderSupport.fileSize` must read the file system every time (`FileManager.attributesOfItem`). Don't switch it to `URL.resourceValues(forKeys: [.fileSizeKey])`: those values are cached on the URL, and the early-abort check polls the growing work file through the same URL that is measured when the pass ends. That once made every pass look tiny, and a 1 MB target produced an 11.69 MB file. As a backstop, `encodeBody` deletes the output and throws `outputOverTarget` if the delivered file is ever over the target.

## File copies: clone first

All internal file copies go through `EncoderSupport.copyFile`. It tries an APFS `clonefile(2)` copy-on-write clone first (instant, no extra space) and falls back to a chunked copy with progress for cross-volume or network destinations. Don't replace it with `FileManager.copyItem` or ad-hoc copying.

## Encoder pipeline

`VideoEncoder` is a `@MainActor ObservableObject` that publishes `progress` and `state` (`.idle | .probing | .encoding | .done(EncodingResult)`). All actual work runs in a detached `Task` calling `nonisolated encodeBody`, which writes back to the main actor via fire-and-forget `Task { @MainActor [weak self] in … }`.

**Sizing model.** `containerOverheadBytes` estimates the MP4 atoms (`stsz`/`stco`/`stss`/fixed) per duration/fps/audio; `effectiveBytes = targetMB·10⁶ − containerOverhead` is the stream budget. It's used to size the audio and pick the first q, and to reject targets that can't hold the container (`targetTooSmallForContainer`) or minimum audio (`targetTooSmallForAudio`). Audio is allocated up to 20% of the budget (snapped to 64/96/128/160 kbps AAC) and is **never dropped**. The search cap, by contrast, is the **real target** (`targetMB·10⁶`): passes are measured as whole files, container included, so subtracting the overhead again would double-count it.

**Single lever.** The encoder uses `kVTCompressionPropertyKey_Quality` (VBR `q ∈ [0,1]`) only. `AverageBitRate` was deliberately removed because Apple's HW HEVC encoder treats it as a hard ceiling that overrides Quality, breaking monotonicity of the q→size mapping. **Don't add it back as a "hint".** Measured on Apple silicon, q→size is monotonic and roughly exponential (hardware k≈2.9, software k≈1.6), quantised in steps of about 0.02.

**Convergence loop.** The decisions live in `SizeSearch` (`SizeSearch.swift`), a pure value type with no I/O: `nextStep()` returns `.encode(qualities:scale:)` or `.finished(reason)`, and `record(_:)` takes the measured sizes and returns a new best if there is one. `encodeBody` only runs the passes it asks for, saves the best file, and reports progress. The search is round-based Regula Falsi on q, hunting for a file ≤ `cap` and ≥ `softFloor` (90% of `cap`). Each round runs `slots` passes in parallel (`withThrowingTaskGroup` in `encodeBody`); the bracket `[loQ, hiQ]` is tightened from the measured sizes. If no pass ever fits, it finishes `.unreachable` and `encodeBody` throws `targetUnreachable` with the smallest size achieved.

**Quality floor and resolution.** Below q≈0.30 at full size the picture falls apart, so with `allowResolutionReduce` on, an overshoot at q ≤ `max(0.30·scale, minQ + 0.0011)` halves the scale (1 → ½ → ¼ → ⅛) and resets the bracket. At ¼ scale and below the floor is `minQ` (0.10) itself, which the lo-floor probe (below) reaches at `minQ + 0.001`; the `+ 0.0011` tolerance is what makes ⅛ reachable. Without resolution reduction, a real overshoot at q ≤ `minQ + 0.0011` ends the search as unreachable.

Key invariants — break these and convergence regresses (`SizeSearchTests` checks them):
- Pass 1 uses `initialQ` (computed from the compression ratio), not the RF formula. RF anchored against the virtual hi seed (`sourceSizeEstimate`) drags the first probe far too low.
- Both bracket ends start as seeds: lo `(0.10, 1 byte)` and hi `(1.0, sourceSizeEstimate)`. `loVirtual` / `hiVirtual` track whether each is still a seed. Seeds are never Illinois-adjusted, and log-space interpolation needs both ends real.
- **Lo-floor probe (single slot).** While lo is still the seed and the last round all overshot, probe `minQ + 0.001` directly. RF against a 1-byte seed only creeps down from above and used to run out of passes on targets near q = 0.10 (no output at all). It also settles "unreachable" in one pass.
- For brackets with two real measurements, the t-formula uses **log-size space** (`t = (log(cap) − log(loSize)) / (log(hiSize) − log(loSize))`) because HEVC q→size is approximately exponential — linear interpolation systematically undershoots a convex curve.
- **Illinois** (after two rounds on the same side) halves the retained end's error in log space: `size = √(size · cap)`. That pulls it toward the cap. Halving the raw size instead (the old rule) pushed the lo end *away* from the cap and slowed convergence.
- When hi is still the seed and lo has been stuck for two rounds, the next probe **bisects toward q=1.0** instead of doing RF, to force a real hi measurement quickly.
- Source-smaller-than-target: if hi is still virtual after a fully-undershoot round and `loQ ≥ 0.90`, accept the best undershoot and exit.

In the model check these changes took single-encoder searches from 4.9 to 3.1 full-pass equivalents on average (p90 13.3 → 5.3) and removed every reachable-but-no-output case. Parallel probes stay evenly spaced across the bracket: spacing them around the RF estimate measured worse.

**Early abort.** Inside each pass, every 100 frames it checks (a) on-disk bytes already > `hardCap` (the target), or (b) projected final size > 2·`hardCap` once `encodedFraction ≥ 0.40`. The 40%/2× thresholds are intentionally conservative — tighter values caused false aborts on high-complexity opening segments. `runPipeline` returns `PipelineOutcome.abortedEarly(frames:bytes:)` and the round projects the full size from it so the bracket still gets a measurement.

**Pump loop.** `runPipeline`'s read/write pump must `Task.sleep` whenever no I/O happened that iteration (the `didWork` flag). Narrower "sleep when no track is ready" conditions hot-spin with no audio track or after audio drains, starving the shared HW encoder (60 → 10 fps with parallel passes). Preserve `didWork`.

**Encoder selection.** `EncodingConfig.encoder` (`EncoderPreference`) chooses the backend: `.automatic` (the app's default: hardware if available, else Apple's software HEVC encoder), `.requireHardware`, or `.software`. The choice is passed as an *encoder specification* (`AVVideoEncoderSpecificationKey` with the VideoToolbox `RequireHardwareAccelerated…` / `EnableHardwareAccelerated…` keys). Don't use the compression property `kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder` for this: it's read-only and only reports which encoder is in use. The software encoder honours `Quality` too, so the size search works on both.

**Hardware slot count.** `BatchQueue.independentVEECount()` maps the chip family from `sysctlbyname("machdep.cpu.brand_string")` → base/Pro=1, Max=2, Ultra=4. Don't count via `VTCompressionSessionCreate`: VT time-shares one engine across many sessions, so that overcounts.

**Sandbox + output writes.** `com.apple.security.files.user-selected.read-write` covers the selected files but **not** creating sibling files in the same folder. Before a run, `ContentView.acquireOutputDirectoryAccess` obtains a directory-level security-scoped bookmark via `NSOpenPanel` (folder picker), cached in `UserDefaults` (`outputDirBookmarks`), and sets `QueueItem.outputDirectoryURL`. `BatchQueue` starts access for the duration of the job. `startAccessingSecurityScopedResource` on a not-yet-existing output file is a no-op — always scope the directory.

## Concurrency

- The app target uses `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Anything used from the encode path must be explicitly `nonisolated` (types such as `EncodingProgress` are declared `nonisolated struct`; helpers live in `enum EncoderSupport`).
- `VideoEncoder` is `@MainActor` for `@Published` updates only; the encode itself runs `nonisolated` so it never blocks the UI.
- `CancelFlag` is a lock-backed `Sendable` box polled from the pump loop. Don't replace it with an actor — a hop per poll on the inner pump would tank performance.
- **Cancellation contract.** `VideoEncoder.cancel()` only sets the flag; it must **not** set `state`. The encoder notices on the next pump iteration, copies its best under-target result (if any) to the output URL, and publishes `.done(.cancelled)` or `.done(.cancelledWithResult)`. `BatchQueue` keeps the job — including output-directory access — alive until that final state arrives; releasing early loses sandbox access for the save.
