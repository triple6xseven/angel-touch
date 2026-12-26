# ZXC Touch architecture

Target: iOS 18, arm64, including iPhone XS Max. Fully local project editing by default. This is a staged implementation, not a feature-complete product.

* EditingCore: platform-independent Swift value types with deterministic timeline and analysis rules; no AVFoundation or UI dependency.
* iOS App: SwiftUI with AVFoundation-backed import, playback, composition and export. Use immutable imported originals and sandbox copies. Audio, effects, and overlays must share one canonical time model across preview and export before claiming parity.
* Rendering: AVFoundation handles codecs and native media timing; Core Image/Metal custom compositing can implement multi-source masks, crop, transform, chroma key and advanced effects. EditingCore defines geometry, not GPU rendering.
* Analysis: choose bounded samples of video/audio; detect border strips conservatively with user-visible crop suggestions; rank potential highlights using independent cues (audio plus visual/text evidence). A heuristic suggestion is not a verified kill or win. Never upload media by default. Future local transcription via supported iOS Speech/Core ML and explicit handling of unsupported devices.
* Performance: instrument preview frame and export time, memory, thermal state, and cancellation on a real iPhone; proxy preview must not modify export resolution or original files.
* Test media: synthetic generated fixtures or explicitly user-provided media only. No protected music is bundled. Users may import their own media locally.

## Roadmap

0.1: working device build, local files import, video preview, timeline editing, trim/split/duplicate and MP4 export. Test export duration and frame/audio continuity.
0.2: native multi-view (one source rendered with independent crop and destination regions); smart crop image/video; photo/audio timeline tracks; chroma key, reverse export and color effects.
0.3: local highlight scan and clip suggestions for recorded games; local or user-approved transcription; captions, edits and export templates.

CI builds an unsigned IPA on a GitHub-hosted macOS runner. Device installation/signing is distinct, requires the user's own Apple account and supported tooling, and is not certified by the CI build. No Apple credentials are stored in the repository.
