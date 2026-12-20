# Quash

**Shrink videos to an exact file size on your Mac.**

Quash re-encodes video to HEVC (H.265) so it lands just under the size you ask for — 25 MB for an email attachment, 100 MB for an upload limit, whatever you need. It uses the Mac's hardware video encoder, so it's fast and stays out of your way.

<p align="center">
  <img src="docs/screenshots/main-window.png" alt="Quash's main window: a drop zone for video files, and settings for the target file size and resolution reduction" width="420">
  &nbsp;
  <img src="docs/screenshots/queue.png" alt="Quash encoding a queue: one video finished at 23.8 MB, one on pass 2 at 62% with 41 seconds left, and two waiting" width="310">
</p>

## Features

- **Hit a target size.** Type a size or pick a preset (25 – 500 MB). Quash searches for the highest quality that fits, typically finishing within 10% under the target.
- **Hardware accelerated.** Uses VideoToolbox's hardware HEVC encoder. On Max and Ultra chips it runs several trial encodes in parallel to converge faster.
- **Batch queue.** Drop in as many files as you like, or send them from Finder with the Quash Quick Action; they're processed one after another.
- **Optional resolution reduction.** When a target is too small to reach at full resolution, Quash can step down to ½, ¼ or ⅛ size instead of producing a blocky mess.
- **Audio always kept.** AAC audio gets a share of the budget (64–160 kbps) and is never dropped.
- **Cancel keeps your progress.** Cancelling a long encode saves the best under-target attempt so far.
- **Stays out of the way.** Progress in the Dock, a notification when each file finishes, and a log window (⇧⌘L) if you want the details.
- **Sandboxed.** Quash only touches the files you choose and the folders you grant it.

## Requirements

- macOS 15.7 or later.

Every Mac that can run macOS 15.7 has a hardware HEVC encoder, and Quash uses it automatically. If the hardware encoder isn't available, Quash falls back to Apple's software HEVC encoder. That still hits the target size, but it's much slower: about 4× in our tests.

## Using Quash

1. Drop video files onto the window or click **Browse Files**. From Finder, you can also right-click videos and choose **Quick Actions → Quash**, use **Open With → Quash**, or drop them on Quash in the Dock. They're added to the queue; nothing starts until you click **Quash**.
2. Set the **Target File Size** and choose whether Quash may **Reduce Resolution if Needed**.
3. Click **Quash**. The first time you save into a folder, macOS asks you to grant access to it. That's the sandbox; Quash remembers the grant.

Each output is saved next to its source as `<name>_quash.mp4` (or `_quash_2.mp4`, and so on, if that name is taken).

## Getting logs

Quash logs each step of an encode: the source details, the audio and video budgets, the quality and file size of every trial pass, early aborts, and errors. If something goes wrong, the log usually shows why. Please include it when you report a bug.

> **Before sharing a log:** it contains the names of your video files and the folders they're in. Look it over before posting it publicly.

### In the app (easiest)

1. Choose **Window → Show Log** (⇧⌘L). Quash records log messages from launch even while this window is closed.
2. Leave the filter on **All**. Use the search field to narrow things down if you like.
3. Click **Copy** to put the log on the clipboard, then paste it into your bug report. Copy only includes the entries currently shown, so clear the search first.

The in-app log keeps the most recent 2,000 messages and is cleared when Quash quits. Copy it before quitting, or use one of the methods below.

### Console.app

Quash also writes to the macOS unified log under the subsystem `HunterCamera.Quash`.

1. Open **Console** (in /Applications/Utilities), select your Mac in the sidebar, and click **Start**.
2. Type `subsystem:HunterCamera.Quash` in the search field and press Return.
3. Choose **Action → Include Info Messages** and **Action → Include Debug Messages**. Without these, Console shows only errors.
4. Reproduce the problem, then select the messages and choose **Edit → Copy**.

### Terminal

Stream messages live while you reproduce the problem (press Control-C to stop):

```bash
/usr/bin/log stream --level debug --predicate 'subsystem == "HunterCamera.Quash"' | tee quash.log
```

Or fetch recent messages after the fact:

```bash
/usr/bin/log show --last 1h --info --debug --predicate 'subsystem == "HunterCamera.Quash"' > quash.log
```

macOS keeps info and debug messages only for a short time. It keeps errors longer. If `log show` comes back nearly empty, use `log stream` and reproduce the problem again. Use the full path `/usr/bin/log`: in zsh, the default macOS shell, a plain `log` runs a different, built-in command.

## How it works

HEVC has no "make it exactly this big" setting. Average-bitrate mode overshoots or undershoots depending on content, and Apple's hardware encoder treats it as a hard ceiling. So Quash uses the encoder's constant-quality mode and searches for the right quality value:

1. Subtract the MP4 container overhead and the audio budget to get the video byte budget.
2. Make a first guess at quality from the source's bitrate.
3. Encode, measure the real size, and narrow the search with a [Regula Falsi](https://en.wikipedia.org/wiki/Regula_falsi) bracket (Illinois variant, interpolating in log-size space). Passes that are clearly going to overshoot are stopped early.
4. Stop when a pass lands between 90% and 100% of the target, then copy the best result into place. The copy is an instant APFS clone when possible.

[AGENTS.md](AGENTS.md) documents the algorithm and its invariants in detail.

## Building from source

You'll need Xcode 27 or later. The project uses Xcode 27's `project.xcproj` format.

```bash
git clone https://github.com/rexbron/Quash.git
cd Quash
open Quash.xcodeproj
```

In Xcode, select the **Quash** target → *Signing & Capabilities* and choose your own team, then press ⌘R. From the command line:

```bash
xcodebuild -project Quash.xcodeproj -scheme Quash -configuration Debug build
```

## Project status

Quash is young. Known gaps:

- Test coverage is still early: unit tests for the sizing math, file handling and queue, plus a few end-to-end encodes. Run them with ⌘U.

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Copyright 2026 Andrew Hunter. Licensed under the [Apache License, Version 2.0](LICENSE).
