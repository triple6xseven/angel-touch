# Research: reusable media evidence, not a second editor engine

ZXC Touch targets ordinary iPhones, including the iPhone XS Max running iOS 18. The central constraint is not the number of features but repeated video decoding and GPU/CPU work. These are engineering references, not imported implementations.

| Reference | Useful idea | ZXC Touch decision |
| --- | --- | --- |
| [Auto-Editor](https://github.com/WyattBlue/auto-editor) | Separate media analysis from choices about what to keep; use multiple signals and margin. | Keep one measured evidence tape, derive independent highlight and quiet-gap suggestions from it, require review. |
| [PySceneDetect adaptive detector](https://www.scenedetect.com/api/) | Nearby-frame context helps distinguish activity from a scene cut. | Bounded local motion evidence and robust baselines; no claim that a camera cut implies a good highlight. |
| [OpenTimelineIO](https://github.com/AcademySoftwareFoundation/OpenTimelineIO) | Editorial instructions reference originals separately from their pixel/audio data. | Keep ZXC's native time model and edits portable and non-destructive; a future interchange adapter can link media without embedding it. No OTIO compatibility claim today. |
| [MLT framework design](https://mltframework.org/docs/framework/) | Sources, filters, transitions and consumers compose into a rendering graph. | Preserve one AVFoundation composition for native preview and export; don't add a second software rendering engine just for AI. |
| [LosslessCut features](https://github.com/mifi/lossless-cut/blob/master/docs/features.md) | Direct-stream copy avoids re-encoding when the media and boundaries allow it. | Future safe fast-export planner must prove codec compatibility, exact boundaries and absence of effects. Do not silently use passthrough for transformed crops. |
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp), [Apple on-device speech](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) | Local speech recognition is possible; language/model/device capabilities differ. | First inspect Apple on-device support on real phones. If unavailable, explicitly decline rather than send private audio; an optional portable model is a separate tested step. |

Apple's [image-generation guidance](https://developer.apple.com/documentation/avfoundation/creating-images-from-a-video-asset) supports bounded thumbnail output instead of native dimensions for analysis. Its [passthrough orientation note](https://developer.apple.com/library/archive/qa/qa1744/) also explains why native passthrough can ignore video composition transformations, and thus requires strict safeguards.

## V4 implementation: Smart Media Index

The previous scanner decoded the video and audio again for every call. V4 records the measured scalar evidence (not decoded media). A versioned, bounded, private cache is keyed to the exact asset/source range and file identity metadata. Two policies consume the same observations:

- Highlights requires corroborating audio and motion evidence.
- Remove quiet gaps proposes kept intervals only after a sustained, measured quiet interval. Missing evidence is unknown, not silence. Match 4 Hz audio to 4 Hz short-clip or 2 Hz long-clip motion; require both audio quarters in each longer half-second bin. Keep context padding, never invisibly discard the original, and show results for review. Direct export builds a separate gapless montage, rather than appending the original footage to the exported selection.

This is not a universal model or proof of understanding gameplay. It provides deterministic, auditable re-editing from the same measurements, and cache hits should avoid both native decoders. Identity metadata is a practical invalidate-on-change guard for immutable app-owned copies; it is not content authentication. The first verification uses synthetic footage with exact repeat results and negative controls, then physical-device testing should measure latency, thermal state, battery and memory with real 1080p recordings. Do not extrapolate simulator time to the XS Max.

## Next focused engineering experiments

1. A verified fast-export plan for simple aligned clips, retaining AVFoundation render for every transform/effect or unqualified boundary. Compare decoded frame identities, duration, audio count/synchronization and elapsed export time. No false lossless label.
2. Speech-to-caption path with local-only authorization, timed edit data and one render path. Model and supported locale must be checked on the actual device.
3. Preview proxy budget and shared render graph: adapt preview resolution under real frame pressure without changing the final output. Compare the same project and seek/cancel workload before/after; exact output frame/range invariants first.

## Caption stage

On the target iOS 18 deployment, use Apple Speech only after the user requests captions. Check [supportsOnDeviceRecognition](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition) and set [requiresOnDeviceRecognition](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) on the recognition request. The app extracts a bounded selected source interval to a temporary audio file and deletes that file on completion or failure. No cloud fallback and no microphone permission. Device language models/availability may prevent recognition; do not claim a supported language without real device verification. First stage has a 60-second selection cap.

Recognized captions are placed in source ticks, not floating presentation positions; clips map those source intervals onto the editorial timeline. The original source and unselected caption ranges remain intact. Users can inspect and edit proposed text, preview active captions, and export a separate UTF-8 SRT. The SRT is not burned into MP4; preview and file timings use the same projection, but the eventual native burn-in compositor must be independently qualified. Synthetic timing and real audio extraction are CI-testable; actual recognition must be validated on a supported iPhone.

## Gameplay highlight evidence and first drafts

[YouTube Create's iOS listing](https://apps.apple.com/us/app/youtube-create-video-editor/id6476327393) and [Edit with AI documentation](https://support.google.com/youtube/answer/16631240) demonstrate a useful product pattern: choose a goal, get an editable first draft, then refine and export. The listed AI feature is geographically limited; ZXC Touch does not assume it is available in every country. ZXC does not reproduce the YouTube UI or integrate its service, music library or video generation.

Game Events is a separate, explicit local scan. Apple Vision text recognition ([VNRecognizeTextRequest](https://developer.apple.com/documentation/vision/vnrecognizetextrequest)) reads bounded frames; exact canonical game-banner phrases are checked for a new, temporally corroborated appearance after observed absence. Only scalar novelty evidence is passed to the ranker, not raw OCR text or media. A candidate still requires independent aligned sound or motion; menus, edited overlays and spectator footage can give false positives. A 5-minute scan cap, fixed sampled frame cadence and no background OCR on normal Highlights keep this experiment bounded. Short-lived or unsupported-language banners can be missed; no verified kill detector, game-specific classifier, or physical-device performance claim.

Draft lengths are ceilings, not promises: 15, 30 or 60 seconds. Choose a deterministic maximum-summed-score subset of whole reviewed windows under an exact tick budget, with source-order playback and no padding, arbitrary extra cuts or edits to originals. Exports remain separate and appendable as editable source references. Next product experiments should be source-owned beat markers and timeline snapping, native caption burn-in, and user-reviewed audio gain/noise processing, not a second cloud editor or a licensed-music dependency.

## Beat Guide: source-owned audio, observed timing

YouTube Create's [audio tools](https://support.google.com/youtube/answer/13521394?co=GENIE.Platform%3DiOS) include beat markers for editing soundtrack layers. The useful engineering distinction is between onset evidence, estimated periodicity and edit policy. [aubio onset documentation](https://aubio.org/aubioonset.html), [librosa beat tracking](https://librosa.org/doc/latest/generated/librosa.beat.beat_track.html), and [Essentia's beat detection tutorial](https://essentia.upf.edu/tutorial_rhythm_beatdetection.html) discuss those stages and the limitations of a single-tempo estimate. They are references, not dependencies or copied code.

ZXC Touch's first Beat Guide analyzes the existing selected audio or video's first audio track, using measured 20 ms RMS bins and bounded duration. It requires periodic, observed transients rather than treating every loud sample as a beat or synthesizing a grid across silence. No raw PCM, imported audio, or track transcript leaves the device. Missing observations cannot turn into zero energy or a fabricated beat. A tempo estimate may be a subdivision or multiple of the musical tempo, and may be unreliable in complex, mixed or tempo-varying recordings; physical-device and diverse real-media accuracy still need testing.

Observed beat markers map from exact selected-source range into project time. A guide may belong to a soundtrack while the editor selects a different video clip. Previous/next jumps are explicit, and Split on beat accepts only a nearby legal interior point on the selected target clip. Normal Split is unchanged. No clip is retimed, no song is downloaded, generated, licensed, or embedded, and no montage is altered without confirmation. If the guide's source selection or staged-file identity changes, the guide becomes invalid. The guide is ephemeral and does not change the persisted project format.
