# H.265 Encoder — macOS SwiftUI Applet

A minimal, polished macOS app that re-encodes any video file into H.265 (HEVC)
at a **user-specified target file size**, using Apple's **hardware video encoder**
via VideoToolbox and AVFoundation.

---

## Features

| Feature | Details |
|---|---|
| Hardware acceleration | Uses Apple Silicon / Intel QuickSync HEVC encoder via VideoToolbox |
| Target size control | Enter any MB value or pick a quick preset (50 MB → 1 GB) |
| Quality presets | Fast / Balanced / Best Quality |
| Live progress | Progress bar, elapsed time, estimated remaining |
| Auto bitrate math | Calculates video bitrate automatically from duration + audio |
| Drag & drop | Drop a video directly onto the window |

---

## Requirements

- macOS 14 Sonoma or later  
- Xcode 15+  
- A Mac with hardware H.265 encoding (all Apple Silicon Macs; most Intel Macs from 2017+)

---

## Project Structure

```
H265Encoder/
├── H265EncoderApp.swift   — @main SwiftUI app entry point
├── ContentView.swift      — Full UI (drop zone, settings, progress, result)
├── VideoEncoder.swift     — AVFoundation + VideoToolbox encoding engine
├── Info.plist             — App metadata + sandbox entitlements
├── Package.swift          — Swift Package build descriptor
└── README.md
```

---

## Setup in Xcode

1. **Create a new macOS App project** in Xcode  
   - Language: Swift  
   - Interface: SwiftUI  
   - Bundle ID: `com.yourname.H265Encoder`  
   - Minimum deployment: macOS 14

2. **Replace / add the source files**  
   Copy `H265EncoderApp.swift`, `ContentView.swift`, and `VideoEncoder.swift`
   into the project, replacing any Xcode-generated stubs.

3. **Merge Info.plist entitlements**  
   In Xcode → target → Signing & Capabilities, enable:  
   - App Sandbox  
   - User Selected File (Read/Write)  
   
   Or paste the entitlement keys from `Info.plist` into your project's plist.

4. **Build & Run** (`⌘R`)

---

## How the bitrate calculation works

```
totalBits     = targetFileSizeMB × 8 × 1,048,576
audioBits     = estimatedAudioBitrate × durationSeconds
videoBits     = totalBits − audioBits
videoBitrate  = videoBits / durationSeconds   (bits/sec)
```

The encoder then passes this `AVVideoAverageBitRateKey` to `AVAssetExportSession`
using the `AVAssetExportPresetHEVCHighestQuality` preset with hardware encoding
automatically selected by VideoToolbox on supported hardware.

---

## Notes

- Output files are written **next to the input file** with `_h265.mp4` appended.
- If hardware encoding is unavailable (rare), the app falls back to software HEVC.
- Very low target sizes (yielding < 500 kbps video) show a quality warning.
- The app is sandboxed; it requests user-selected file read/write access only.
