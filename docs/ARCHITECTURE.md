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

## Native framing stage

`ClipVisualLayout` is an optional persisted crop and synchronized two-region layout. A missing layout preserves existing v1 projects; opening a new layout project in v1 is not supported because older code ignores the new field. Source rectangles are normalized in upright display coordinates and mapped back to source clean-aperture coordinates before AVFoundation crop/transform. MultiView adds a separate picture lane only; the original clip's audio is inserted once. Unsupported square-pixel/orientation cases produce an explicit error rather than a misleading preview. Smart Crop samples at most seven selected video times or one image; it is conservative and cannot prove that unsampled content is absent. Large frames use bounded analysis with a protective margin.

Debug-only Simulator builds can generate synthetic media on-device and run a real export check: a two-color test image checks the actual MP4 crop and both MultiView output positions. A generated demo clip is used solely for genuine app screenshots. The screenshot and render receipt are uploaded as artifacts even if the simulator smoke fails. Neither constitutes an iPhone performance or full-format compatibility test.

## Highlight and pixel-magnet stage

Only recorded local media is scanned. PCM energy is aggregated into quarter-second bins from the selected source range; decoded audio is not retained. The visual pass uses real frame times, at most 4 Hz for short clips and 2 Hz for long clips, retaining only the previous 160×90-or-smaller gray frame and filtering exposure shifts, isolated broad changes and small HUD noise. A candidate needs independent matching audio and motion cues. It is not a verified game-event detector; silent footage may have no result. Clip scans are capped at 900 seconds, and all suggestions are relative to the selected source range. Review uses the native single-clip composition and adds new clips at the project end as one undoable operation. No automatic deletion or upload.

Source pixel dimensions are obtained from original file metadata and stable square-pixel video geometry, not from thumbnails. Pixel magnet rounds the selected edge to the original grid and provides 1-pixel nudges while preserving the opposite edge. Corner-only artifacts that do not form removable edges are intentionally not auto-trimmed. For still images above the current proxy size, a source-pixel grid is not proof of full-resolution pixel rendering.

Debug native highlight smoke includes a silent baseline, an audio-only peak, a motion-only peak, a dual-cue interval, anti-phase stereo RMS with partial bins, and a trimmed-source review mapping. Tests do not establish precision on real gaming recordings.

## Native clip audio mixer

`ClipAudioEnvelope` is optional project metadata; older files decode with unity gain and no fades. Do not edit and resave an envelope-bearing workflow with a prior editor build: it may ignore the new optional field. The envelope is anchored in absolute source time and must cover the selected half-open source range. Its piecewise-linear amplitude is bounded to 0–1, with exact integer breakpoints and a non-overlapping fade-in/fade-out budget. Trimming, splitting, duplication and highlight slices retain the same source-time curve rather than changing already-audible transitions. Reapplying controls on a selected clip intentionally reanchors the curve. Image clips do not have audio effects; reverse rendering remains unsupported.

The media pipeline builds one native audio mix parameter per affected logical audio lane (the [native mix](https://developer.apple.com/documentation/avfoundation/avmutableaudiomix/inputparameters) leaves unaffected tracks at their default behavior), maps the actual available audio track intersection (including delayed or fractional starts) into timeline time, and uses the same mix for AVPlayerItem and every export path. MultiView still uses the original audio once. Unity-only projects avoid building a mix. Every following audio segment on an affected lane explicitly establishes its own gain, so the former segment's mute or fade cannot leak forward. Separate overlapping lanes remain independent and may sum; this stage does not implement a limiter, automatic gain control, per-channel effects, or time stretching. Local analysis is intentionally independent of editing gain so a subsequent slider adjustment does not invalidate source evidence.

The DEBUG simulator regression uses disposable diagnostic PCM, not music or user media, and verifies decoded MP4 audio against expected gain, mute, fades, clip adjacency and independent mixing. Source bytes and timeline shape are checked; a native pass proves the synthetic fixture, not device performance or full input-format coverage.

## Streaming caption export

Caption plans and SRT share source-time projection. A bounded integer sequence accepts only the native 30 fps frame timestamps `0, 20, 40, …` within the 600 Hz project duration, including a partial final frame if present. The separate captioned path reads AVFoundation-composited frames, pre-rasterizes only distinct caption texts in bounded textures, overlays active caption textures by the exact frame tick, and sends frames to a native H.264 writer. It preserves the original composition for playback and standard clean export. No Core Animation tool or second lossy video encode is used. Audio is read from the same composition through the native audio mix reader and muxed as AAC. Frame order, end time, actual written streams, cancellation and bounded workload are required, not inferred from a success callback. Diagnostic fixtures include real final-video pixels and OCR; device-specific speed and full HDR/media-format support are not established by this path.

## Native clip color grade

`ClipColorGrade` stores optional validated integer controls, not rasterized media. Neutral values are removed by the setter. Older projects decode without a grade; an earlier editor version may discard the new optional grade when resaving. Trim, split, clone and highlight source slices carry the grade with the clip. The pure linear-light SDR matrix combines exposure, red/blue warmth, Rec.709 luminance-based saturation and contrast around middle gray; values are clamped at the final grade boundary. No cloud model, LUT download or source modification is involved.

A project with no active nonneutral grade keeps the existing native built-in composition path. With a grade, the existing interval sweep uses immutable typed custom-compositor instructions, with the same picture order, source crop and display transform. The renderer conjugates top-left native geometry into Core Image's bottom-left coordinates before projecting each picture, grades the source picture rather than the black letterbox, and composites sources in their established order. Audio remains the same independent mix; native preview, clean MP4 and streaming captioned export consume the same graded composition. The caption export copy is required to preserve its custom compositor class. The graded route accepts stable square-pixel, full clean-aperture inputs only; output is SDR Rec.709, not an HDR or arbitrary clean-aperture editor. A bounded reusable CI context, cancellation and explicit invalid-frame errors keep this path separate from ordinary neutral editing.

Native smoke uses disposable synthetic media and decoded output pixels, including geometry and neutral controls. Simulator evidence does not establish physical-device FPS, thermal behavior or exhaustive codec compatibility.
