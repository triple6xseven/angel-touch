# Angel Touch

A native iPhone and iPad editor for local videos, photos and audio. Bring media into a project, keep the originals and choose which edits to apply. Editing works offline once your files are on the device. An iCloud or Files provider may need to download an original first.

[Download build 161](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-161) · [Release verification](https://github.com/triple6xseven/angel-touch/actions/runs/52448673142) · [Roadmap](docs/ROADMAP.md)

**In the editor.** Trim and retime clips, mask part of the picture, then export an MP4. For a still, select a subject, brush the edges and save a transparent PNG. The project keeps the originals. The landscape workspace has resizable panels, a compact preview and quick tools.

**Verified release.** Angel Touch 0.3.29 (build 161) at [`a930818`](https://github.com/triple6xseven/angel-touch/commit/a930818efceb05c9ef553dba789a27a51f7bbfa3) passed [324 Swift tests](https://github.com/triple6xseven/angel-touch/actions/runs/52448673142/job/162249105131), five Python tests and [native Simulator checks](https://github.com/triple6xseven/angel-touch/actions/runs/52448673142/job/162249104821). The [privacy test](https://github.com/triple6xseven/angel-touch/blob/a930818efceb05c9ef553dba789a27a51f7bbfa3/App/DebugPrivacySmoke.swift) checks decoded MP4 pixels in a selected region and tracks a moving test target. [Caption verification](https://github.com/triple6xseven/angel-touch/blob/a930818efceb05c9ef553dba789a27a51f7bbfa3/App/DebugCaptionBurnSmoke.swift) checks rendered frames and timing.

**Tested on my iPhone.** I use Angel Touch regularly and have confirmed smooth, responsive operation with no noticeable lag, including the resizable landscape workspace (December 29, 2026). Initial real-device compatibility is established. I treat numerical performance benchmarks and testing of new releases as separate work.

**Since build 161.** [Timeline navigation](https://github.com/triple6xseven/angel-touch/pull/58), [IPA package verification](https://github.com/triple6xseven/angel-touch/pull/60) and [Fast Markup crop and navigation](https://github.com/triple6xseven/angel-touch/pull/71) have merged to main. They are not in the build 161 download. The [roadmap](docs/ROADMAP.md) distinguishes released features, changes in review and remaining work. See [Export and backup limits](#export-and-backup-limits) for supported outputs.

## Get the build

Download the [unsigned build 161 IPA](https://github.com/triple6xseven/angel-touch/releases/download/angel-build-161/Angel-Touch-unsigned.ipa) for iOS 18+ arm64. The file is 7,372,369 bytes. Compare its SHA-256 with [the published checksum](https://github.com/triple6xseven/angel-touch/releases/download/angel-build-161/SHA256SUMS).

```text
7d93158acf551edfddceb3657b785621559b6bb77d25d4c7cb48690fa79cf63c
```

Use local signing with your own Apple account. Keep the same signing identity and bundle ID (`io.github.triple6xseven.zxctouch`) when updating. An older installation using the separate `angeltouch` identifier has its own data container. Back up important drafts before removing any installation. The [release list](https://github.com/triple6xseven/angel-touch/releases) and [AltStore Classic source](https://github.com/triple6xseven/angel-touch/releases/latest/download/altstore-source.json) follow subsequent releases.

## Make a first edit

1. Open **Projects**, start a draft and add video or pictures from Photos. Files also accepts audio. Ordered multi-selection imports in sequence and commits as one undoable edit.
2. Rotate to landscape to resize the workspace. Use the timeline ruler to seek, select a clip, then trim or split. The clip menu includes segments too narrow to tap. **Arrange** moves a clip earlier or later on its lane. Ripple edits shift later clips on that lane and preserve other tracks.
3. Set a still to 0.25–60 seconds. Use **Frame → Motion** for a push, pull, drift or punch. Apply a slideshow pattern to unanimated photos, or **Close gaps** to compact one lane. Select the second picture at an adjacent main-track cut to add a fade through black.
4. Adjust gain, mute and fades per clip. Change forward playback with constant rates, stepped velocity sections or Smooth Join. A freeze frame inserts a still at a supported boundary and shifts all lanes to keep them aligned.
5. Export a clean or captioned MP4. For a separate soundtrack choose M4A. For a clean frame pause and export PNG, up to 1920 pixels on the longest edge. Share completed files to keep them.

### Picture tools

- **Frame → Green screen** previews the selected source on a checkerboard. Adjust the threshold, softness and shadows. **Overlay at playhead** places the picture on an available upper lane. A keyed area reveals the lower picture or the black canvas.
- Adjust exposure, contrast, saturation and warmth. Timed effects include glow, RGB split, camera shake, camera motion blur, film grain, vignette and tilt shift. Set keyframes or use an envelope. Stack up to three compatible effects. Camera blur already includes shake.
- **Privacy mask** lets you cover, blur or pixelate one region. On forward video, try **Find face** or track the selected region for up to 30 seconds. Review the entire result, especially occlusions. Source files, source-frame tools and thumbnails remain unmasked. A mask cannot guarantee anonymity.
- **Background repair** copies a patch from a frame where an object is absent. Choose a fixed shot with stable lighting. Movement or changing backgrounds can expose the patch.

### Cut out a photo and refine the edges

Open **Photo studio** and choose a local image or source frame. With **Cutout → Magnet**, tap a subject to select it with Apple Vision. Use **Add** or **Remove** to change the selection, then **Erase** and **Restore** to correct fine edges. Compare with the original and inspect the outline on a contrasting background. Use Retouch, Looks or Adjust as needed.

Export PNG to keep transparency. You can also create a JPEG copy or add a copy to the timeline. Save before closing the session. **Fast Markup** supports up to ten photos with independent stroke histories and saves new PNG copies up to 4096 pixels. For screenshot borders, **Fast Crop** also offers an explicit reversible Photos edit when access and source identity permit.

### Find an edit in a long recording

- **Highlights** looks for both sound and motion. **Motion picks** also works on silent footage. Review the suggested windows in a 15, 30 or 60 second draft. **Keep this shot** reserves a manual selection even when the scanner finds nothing.
- **Game Events** checks visible text against other measured cues. OCR may miss short banners or misread overlays. **Beat Guide** uses detected attacks from a selected local source. Review a nearby beat before splitting at it.
- **Captions** uses on-device Apple Speech when the device and language support it. Select up to 60 seconds, correct the text, then export UTF-8 SRT or a captioned MP4. There is no online recognition fallback.

## Export and backup limits

| Route | What to expect in build 161 |
| --- | --- |
| Regular movie | 30 fps. A clean export can request up to UHD 8K with compatible media and an available encoder. A larger canvas cannot add missing source detail. Encoder availability depends on the device and source; choosing 8K is not a compatibility guarantee. |
| Captions and custom picture effects | Supported routes are bounded to UHD 4K. Color effects use an SDR workflow. |
| Background movie | One immutable snapshot, up to 1920 pixels per side and 1920 × 1080 pixels total. Later edits stay separate. iOS can end the available background time. |
| Editable backup | Up to 512 originals, 4 GiB total original bytes and an 8 MiB manifest. A valid project with 513 assets exceeds the archive limit even if its clips are short. |

From **Projects → … → Create project backup**, share the `.angeltouch` file to Files. It includes the edit and originals, with integrity checks and no encryption. Keep it private. **Restore project backup** creates a separate project. Leave free space for both files and restored originals. If an archive exceeds a limit, keep the existing installation and original files intact. A movie export preserves the result but cannot restore an editable timeline.

Back up **before** trying newer effects. An older reader may reject a newly introduced effect or curve even within format v9. Effect stacks require v10. Restoring a pre-edit backup gives you a compatible copy.

## Develop and verify

- Run `swift test` with Swift 6, then `python3 -m unittest discover -s scripts -p 'test_*.py'`.
- On macOS with an iOS 18-capable Xcode and XcodeGen, run `xcodegen generate` and open `AngelTouch.xcodeproj`.
- [CI](.github/workflows/ios.yml) runs `editing-core` and `ios-native`. The latter builds unsigned arm64 Release, then runs the Debug Simulator app with generated media. Publication requires both jobs to pass on the current main commit.

Read the [architecture](docs/ARCHITECTURE.md), [research and test design](docs/RESEARCH.md) and [roadmap](docs/ROADMAP.md).

License [MIT](LICENSE).
