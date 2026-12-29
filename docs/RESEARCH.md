# Angel Touch research and verification

**Owner-tested (qualitative) · 29 December 2026.** The owner describes the version used on a real iPhone as smooth, responsive and polished, with no noticeable lag. The 28 December feedback emphasized the resizable landscape workspace and compact preview and transport. The build was unspecified. Record this as feedback about usability. Measuring frame pacing, memory or heat requires a separate run.

**Shipped on main / released.** [0.3.29 · build 161](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-161) corresponds to [`a930818efceb05c9ef553dba789a27a51f7bbfa3`](https://github.com/triple6xseven/angel-touch/tree/a930818efceb05c9ef553dba789a27a51f7bbfa3). Both required CI jobs passed. The baseline regression run passed 324 Swift and 5 Python tests. The [architecture](ARCHITECTURE.md) describes the implementation at this checkpoint.

## Where editors lose control

Public reports suggest questions to test. Two reports cannot establish prevalence, and product behavior can vary by platform and version.

| Evidence | Implication for Angel Touch | Test for a future change |
| --- | --- | --- |
| [CapCut export troubleshooting](https://www.capcut.com/help/how-to-remove-pro-features) describes checking the entire timeline and cover. A [mobile user](https://www.reddit.com/r/CapCut/comments/1vf44i5) had trouble locating a blocking operation after many cutouts. A [desktop user](https://www.reddit.com/r/CapCut/comments/1plaej6) encountered a similar problem near a deadline. | Identify an unsupported operation while the user can still change it. Name the clip, track and affected output. | Place one incompatible edit among 100 clips. Offer a jump to the edit and a supported export option. Cancel and verify no edits or files changed. |
| [CapCut's subtitle import guide](https://www.capcut.com/help/how-to-import-subtitles) directs mobile users through another platform or manual entry for an existing subtitle file. | Keep captions usable independently of a speech model or account. Build 161 already exports UTF-8 SRT. Direct local SRT import is a possible extension. | Open an external SRT offline. Reject invalid timing and encodings. Preview mapping onto repeated or retimed clips before applying. |
| [YouTube Create's editing flow](https://support.google.com/youtube/answer/16631240) starts with an editable draft. [Its audio tools](https://support.google.com/youtube/answer/13521394?co=GENIE.Platform%3DiOS) include beat markers. | Let the editor inspect each suggested interval, preserve a chosen shot and move a cut manually. | With the same source, compare accepted intervals before and after a pin. Verify exact manual movement near an observed beat. |

## Baseline techniques

### Reuse measurements and separate decisions

[Auto-Editor](https://github.com/WyattBlue/auto-editor) separates media analysis from editing choices. [PySceneDetect](https://www.scenedetect.com/api/) provides a reference for comparing a change with local context. Angel Touch's Smart Media Index stores bounded scalar evidence keyed by asset, source interval and file identity. Identity metadata helps invalidate a cache when an app-owned source changes. It provides no content authentication.

- **Highlights** needs corroborating sound and motion. A sensitive review path can consider weaker dual cues. A single loud peak or one moving frame is insufficient.
- **Remove quiet gaps** needs sustained measured quiet. Missing samples stay unknown. Keep context padding, present proposed intervals and wait for confirmation.
- **Motion picks** uses a separate visual pass for silent footage. **Keep this shot** reserves a manual pin before ranked windows consume the budget. The draft can be shorter than its 15, 30 or 60 second ceiling.
- **Game Events** requests a bounded [Vision text scan](https://developer.apple.com/documentation/vision/vnrecognizetextrequest). A new banner appearance needs corroboration. Edited overlays or spectator footage can mislead the detector. Short banners may disappear between samples.

Test repeated scans of one source, changed source identity, a missing frame, anti-phase stereo, silent action, static pictures and isolated flashes. Compare exact chosen intervals and original bytes. Use owner-supplied recordings locally to evaluate false positives.

### Separate attacks, tempo and edit policy

[aubio](https://aubio.org/onset.html), [librosa](https://librosa.org/doc/latest/generated/librosa.beat.beat_track.html) and [Essentia](https://essentia.upf.edu/tutorial_rhythm_beatdetection.html) illustrate different parts of onset and beat analysis. They serve as references. Beat Guide uses measured 20 ms RMS bins on a selected local source. It requires periodic observed transients. A tempo estimate can be a multiple or subdivision of the intended pulse.

The current guide projects observations through the selected source range. A user can select a different picture clip, then explicitly split near a legal interior beat. Source changes invalidate the guide. Silence, gaps and missing samples must never create a synthetic grid. Future snap integration should consume only verified read-only observations.

### Keep the timeline independent of display geometry

[OpenTimelineIO](https://github.com/AcademySoftwareFoundation/OpenTimelineIO) separates editorial instructions from media. [MLT](https://mltframework.org/docs/framework/) documents a composable processing graph. Angel Touch uses its native project model and AVFoundation. Neither external interchange nor a second renderer is required for analysis.

[Apple's playback guidance](https://developer.apple.com/documentation/avfoundation/monitoring-playback-progress-in-your-app), [scroll geometry](https://developer.apple.com/documentation/swiftui/view/onscrollgeometrychange%28for%3Aof%3Aaction%3A%29) and [motion guidance](https://developer.apple.com/design/human-interface-guidelines/motion) inform the workspace. Isolate time updates to the playhead. Keep simultaneous lanes, real gaps and exact clip widths visible. Preserve a menu path for narrow clips and use [bounded image generation](https://developer.apple.com/documentation/avfoundation/creating-images-from-a-video-asset) for thumbnails.

[LosslessCut](https://github.com/mifi/lossless-cut/blob/master/docs/features.md) provides a useful direct-stream export reference. [Apple's passthrough note](https://developer.apple.com/library/archive/qa/qa1744/) describes an orientation hazard. Any future fast path needs compatible codecs, aligned boundaries and proof that transforms and effects remain correct.

### Recognize and render captions locally

Check [on-device speech support](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition) after the user requests captions. Set [local recognition](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) and refuse unsupported conditions. Build 161 extracts at most 60 seconds of selected audio, maps text to source ticks and lets the user correct results. [whisper.cpp](https://github.com/ggml-org/whisper.cpp) is a study reference only.

For MP4 output, map half-open cue intervals to the actual 30 fps grid and reject cues too short to show. The current picture route reads a verified, silent rendered intermediate, overlays bounded textures and writes the final video. The original mix supplies audio once. Audio-only projects use a generated black canvas. Check frame count, late captions, OCR, sound, duration and source bytes in the decoded output.

### Check the whole photo mask

[Apple's Vision walkthrough](https://developer.apple.com/videos/play/wwdc2023/10176/) explains instance labels and soft masks. [Pixelmator selection tools](https://support.apple.com/guide/pixelmator-pro/modify-selections-pix6e781ba66/4.4/mac/26) and [iMovie pan and zoom](https://support.apple.com/en-gb/guide/imovie-iphone/knac3eec39c6/ios) are references for manual correction and framing. Magnet reuses a foreground inference across taps. The local search extends up to 2% of the label grid's short side, capped at 32 label pixels. A background miss preserves the previous selection.

Use local JPEG, rotated HEIC and transparent PNG inputs offline. Try overlapping people, hair, foliage, low contrast and no foreground. Compare Add, Remove, Erase and Restore at several zoom levels. Inspect the exported alpha edge over light and dark backgrounds, then reopen a timeline copy. Compare memory use and cancellation on a large camera original.

## Evidence still needed

| Status | Boundary |
| --- | --- |
| Simulator-qualified | [Native fixtures](../scripts/capture-simulator.sh) check selected synthetic masks, decoded PNG and MP4 pixels, timing, audio and negative controls. Synthetic labels cannot measure segmentation quality on real hair or foliage. |
| In review / next | Keep [#54, #56, #57 and Creator Tools](ROADMAP.md) separate from the released baseline. Test mounted interactions, actual seek positions, source identity changes, interruption and recovery on the exact candidate. |
| Unsupported | No accuracy guarantee for speech, gameplay events, privacy coverage or beat estimates across arbitrary sources. No phone performance conclusions from simulator screenshots or algorithm timings. |

For a timeline comparison, hold source, zoom, viewport and gesture sequence constant. Compare indexed intervals with a full scan on 8,192 clips. Record build time and query percentiles separately. On a real phone record the model, OS, revision, media properties, frame pacing, peak memory and thermal state. Use equivalent cold and warm runs.

## Archived caption experiments · through 29 December 2026

Early Core Animation exports terminated in two Simulator runs during captioned output. The failure stage was isolated without establishing a specific OS defect. A subsequent [composition reader](https://developer.apple.com/documentation/avfoundation/avassetreadervideocompositionoutput) delivered 0/1 followed by 3/30 for the 12 fps fixture, skipping output-grid ticks even with a timing track. These observations motivated the silent intermediate and explicit decoded timestamp validation before the [final writer](https://developer.apple.com/documentation/avfoundation/avassetwriter). An audio-only fixture once produced 101 of 150 expected black frames, which motivated the explicit black-canvas grid.
