# Contributing to Quash

Thanks for your interest in improving Quash! Bug reports, fixes, and features are all welcome.

## Reporting bugs

Open an issue with:

- your macOS version and Mac model (chip matters: base / Pro / Max / Ultra, or Intel)
- the source video's format, resolution, duration, and size, plus the target size you chose
- what happened versus what you expected
- the log: open **Window → Show Log** (⇧⌘L), click **Copy**, and paste it into the issue. See [Getting logs](README.md#getting-logs) for other ways to get it, and check it for file names you'd rather not share.

Please don't attach videos you don't have the rights to share.

## Development setup

1. Install Xcode 27 or later; the project file uses the Xcode 27 `project.xcproj` format. Quash targets macOS 15.7+.
2. Clone the repo and open `Quash.xcodeproj`.
3. Under *Signing & Capabilities*, pick your own development team for the **Quash** and **QuashAction** targets. **Don't commit that change.** The project keeps `DEVELOPMENT_TEAM` empty on purpose.
4. Build and run with ⌘R.

Before opening a pull request, make sure the app builds without new warnings and the tests pass (⌘U in Xcode, or):

```bash
xcodebuild -project Quash.xcodeproj -scheme Quash -destination 'platform=macOS' test
```

Add tests for new logic. Use Swift Testing, and see the Tests section in [AGENTS.md](AGENTS.md).

## Read AGENTS.md first

[AGENTS.md](AGENTS.md) describes the architecture and, more importantly, the encoder invariants. These look like they could be "simplified" but are there for measured reasons:

- `kVTCompressionPropertyKey_Quality` is the encoder's **only** rate control. Don't add `AverageBitRate`.
- The pump loop's `didWork` sleep, the early-abort thresholds, and the `bracketHiVirtual` logic each fix a real regression.
- `VideoEncoder.cancel()` must not set `state`.
- All internal file copies go through `EncoderSupport.copyFile` (APFS clone first).

If you change the convergence loop, include before/after logs (pass count and final size against target) for a few different sources in your PR.

## Code style

- Swift with SwiftUI; 4-space indentation; `PascalCase` types, `camelCase` members.
- The app target defaults to `MainActor` isolation. Mark encode-path code `nonisolated` explicitly.
- Prefer async/await over Combine for new code.
- Avoid force unwrapping.
- Comment the *why* of non-obvious logic, especially anything tuned from measurement.

## Pull requests

- Keep each PR focused on one change, and explain the motivation in the description.
- Make sure the project builds, and describe how you tested (sources, targets, chip).
- AI-assisted contributions are welcome. Point your agent at [AGENTS.md](AGENTS.md), and review what it produces as carefully as your own code.

## License

By contributing, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE), the same license as the project.
