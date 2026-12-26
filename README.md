# ZXC Touch

Local-first AI video editor for iOS. The goal is a fast, touch-first, non-destructive editing workflow on everyday iPhones, with smart crop, multi-view vertical clips, and offline highlight suggestions.

**Early development.** The first native editor includes Files import (video, still image and audio), Photos video import, non-destructive clip edits, undo/redo, canvas presets, local project persistence, AVFoundation preview and MP4 export. These are implemented in source; CI compiles the app, and real-device validation is still required.

The portable `EditingCore` contains conservative border detection, portrait multi-view layout, a chroma key matte reference, and multi-cue highlight ranking; these foundations are not yet connected to the native renderer or footage analysis UI. Reverse is supported in timeline metadata, not media rendering. Automatic transcription and captions are next-stage work. See the [architecture](docs/ARCHITECTURE.md).

## Develop

* Swift 6: `swift test` runs the portable core on Linux or macOS.
* macOS with Xcode supporting iOS 18: `brew install xcodegen`, `xcodegen generate`, open `ZXCTouch.xcodeproj`.
* GitHub Actions creates an unsigned device IPA artifact; sign locally with your own Apple account before installation. No credentials in this repository. A successful build alone is not a real iPhone test.

License: MIT.
