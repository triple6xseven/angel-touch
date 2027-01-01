# Extract the original audio

Choose a video in the timeline and press **Shift–E** with keyboard focus. You can also use its context menu, **Commands and shortcuts**, or the **Extract original audio** button in **Audio mix**. These paths open the same local track picker. Change the shortcut in the command palette. Existing shortcut maps keep their assignments.

1. Choose a numbered audio track. The picker shows a language when the source provides one. The native track ID controls extraction even when two streams share the same format or name.
2. Choose a format and press **Extract audio**. Extraction uses the complete original recording, including material outside the trimmed clip. Volume, fade, reverse, timeline edits and video-only lead-in are excluded. Use the existing timeline audio export for the edited mix.
3. Listen to the result, drag it to another app, tap **Save to Files**, or use **Share audio**. The system shows installed destinations that accept the file. Saving to a local folder keeps the workflow offline. Sending to a network service is your choice in the share sheet. Recipients get a copy. No address, recipient or destination is preselected.

### What gets verified

- **Original packets · M4A** uses a pass-through reader and writer for supported AAC-LC and Apple Lossless tracks. After writing, both files are read again. Packet sizes, order, bytes, timing, audible trim, format and track duration must agree. Copying AAC retains the source's existing compression. A new container has different file bytes.
- **32-bit float · WAV** writes the decoded mono or stereo samples at the source rate. The app verifies the RIFF header and the full PCM digest after reopening the file. The result can be much larger. It cannot restore information previously removed from a lossy source.
- **Limits** include 64 audio tracks per video, native rates of 8–192 kHz, a 2 GiB output ceiling, one active extraction per process, and local staged videos. Unreadable files, absent audio, protection, ambiguous format changes, unsupported edits and incompatible codecs fail closed. No automatic re-encoding, downmix or upload. Availability can vary with the installed Apple frameworks.

The result is a temporary file with a neutral name. Save a copy before closing. The in-memory cache retains at most 16 matching verified source copies with a combined size of at most 64 MiB. Rendered clips and larger files are never cached. Original and result identities are checked at publication. The app checks the result again on transfer. Changing a source invalidates reuse. A failed operation cleans only its own unpublished output. A sheet or transfer retains its result. Once the last owner releases it, a 60-second handoff grace period precedes cleanup of that one unchanged file. iOS controls temporary storage if the process exits first.

## Export clip audio

In **Audio mix**, choose **Export clip audio** to create a stereo 48 kHz float WAV of the selected clip. This uses the first audio track through the same composition and audio mix used by the editor. Trimming, forward speed and gain ramps apply. Other clips are excluded. The export can include an unapplied mixer draft. Closing it leaves that draft intact. **Apply** still controls the project edit. To preserve the source encoding instead, select the full original track using **Extract original audio**.

The export checks the project's 600 Hz duration, audio coverage and every written PCM byte after reopening the file. A missing track, empty audio selection, unsupported reverse, ambiguous output timing or payload over the file limit blocks completion. Gaps are filled only where the composition actually has an empty interval. The verification applies to the rendered samples. Mixing and resampling can change the input samples.

## Sound library

Press **L** with timeline keyboard focus or open **Sound library** from the command list or the music note button. Older saved layouts keep all their existing keys. Assign this command by hand if it has no shortcut.

- Tap **+** and choose a downloaded sound in Files, or drop one audio file from another app. A compatible source has one readable audio track and no video. Supported extensions include M4A, WAV, MP3, AAC, CAF, FLAC and AIFF, subject to complete decoding on this device. Choose the track in the video extractor first for a movie.
- After either audio export, use **Add to sound library** to keep an independent copy. The library stores up to 2,048 sounds or 8 GiB total, with a 2 GiB individual limit. Matching content is detected even if renamed.
- Tap a sound to listen. Seek, skip five seconds, switch sounds in the filtered list, or tap A and then B to loop at least 0.1 seconds for audition. Collapse the player while browsing. Closing the library, leaving the foreground, losing headphones and interruptions stop or pause audition. The A–B markers are temporary listening controls.
- Use the ellipsis to rename a sound, add tags, mark it as a favorite, share a copy or remove it. Library labels remain separate from embedded file metadata. Share or drag transfers only the original audio file, which may contain personal metadata. Check the recipient and destination yourself.
- Use **Share audio** and **Save to Files**, then import that copy into any project. Direct **Add to timeline** appears only with a configured editor host. The [insertion contract](SOUND_LIBRARY_HOST.md) uses the editor's ordinary import and one undoable history operation; the production host was qualified in build 288 and again in build 295. Deleting the library entry leaves existing project copies alone.

See the [media roadmap](ROADMAP_MEDIA.md) for conversion, quality controls, metadata editing, EQ and lock-screen playback.


### Playlists

[Build 295](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-295) supports named ordered playlists, local persistent references, foreground play/shuffle/next/previous, and explicit Stop. A playlist does not duplicate the original file. Natural completion and the favorite-refresh race are checked by the native receipt; background and lock-screen playback remain separate work.

The next candidate adds **Add N displayed sounds to playlist**. Filter by title,
tag, file type or favorite, choose a sort order, then capture those exact displayed
IDs and choose an existing playlist or a new name. Existing members remain in
place and new references append in captured order. In Manage playlists, search
for matching sounds and add them together in one local preference transaction.
Duplicate references are skipped; stale membership, newly unavailable sounds,
or capacity errors refuse the whole edit. The private library lease remains held
through the preference commit; existing historical references are retained. The preview of the captured selection is visible before
creation. No media bytes are copied, uploaded, or modified. Native persistence
and a mounted favorite-filter workflow are required before this next candidate
is promoted to the public release.

### Edit file information

Choose **File metadata** in a sound's menu to inspect the recording, edit supported WAV or M4A tags, compare changes and save a separate verified copy. **Library name and tags** only changes local search labels. See [formats and limits](MEDIA_DETAILS.md#sound-library).

## Convert a library sound

Open the ellipsis on a saved recording and choose **Convert or compress**. Import through Files first if the recording is outside the library. Choose the output family and an available setting, then **Create copy**. This command works on the whole file, not just its A–B listening interval.

| Format | Settings offered when supported | What changes |
| --- | --- | --- |
| WAV | 32-bit float or 16-bit integer | Float keeps the decoded samples. The integer choice rounds to the chosen grid. |
| M4A · ALAC | 16 or 24 bit | Compresses the rounded PCM without further loss. The preflight size describes uncompressed PCM. |
| M4A · AAC | 96, 128, 160, 192 or 256 kbps | Lossy. AAC choices depend on encoder support for this channel count and sample rate. The resulting bit rate is measured from the packet bytes. |

The converter accepts readable mono or stereo on the original sample clock, with a 2 GiB limit for input and output. It keeps both channels, rejects unsupported configurations, inspects presentation timing and checks the decoded output to its end. PCM and ALAC checks also compare the full decoded sample digest after the selected rounding. The copy has a neutral filename. File tags and artwork are not transferred. It contains the complete recording, including material beyond any project trim. Use **Export clip audio** first to limit the source to a clip.

The bars show byte sizes. The difference is storage saved or added. The signal readings are a sample peak and an unweighted RMS across the decoded samples in dBFS. Listen using **A · Original** and **B · Copy** to compare the same point. Switching keeps the position and pause state when possible. Mark A and B on the transport to audition a loop. The comparison does not change system volume or loudness-match the files.

Share, save to Files, drag the generated copy or add it as a new sound. The app never replaces a source to achieve a smaller library. The shared copy retains a temporary lease. **Try another setting** closes the current comparison and returns to the choices. Cancellation does not publish a result to the user. Original media, project edits and active shortcut settings stay intact.

### Edit a library sound

Select **Edit audio and EQ** in the sound’s menu. This working copy lives outside the project. Open it from the library after saving an exported clip or extracted track, or import your own audio. Range handles act on the original PCM sample clock. Drag either edge, enter seconds or sample frames, nudge by one sample frame or play the original and choose **Use A–B**. Zoom up to 64×. The waveform shows 4,096 or fewer absolute peak bins across the whole file. It cannot show detail within one bin. For exact boundaries use the numeric controls.

**Keep** exports only the selection. **Cut out** removes it and joins the neighbours directly, which may click. **Silence** zeros both channels throughout the selection without shortening the file. The end point is exclusive. Short edits can use fades down to a single sample. Fades apply to the two outer edges after the edit. The sheet keeps up to 40 undo steps (⌘Z and ⇧⌘Z). Closing discards the session.

**Gain and EQ** has 80, 250, 1,000, 3,000 and 10,000 Hz controls when supported by the native sample rate. Each offers ±12 dB. The [peaking filters](https://www.w3.org/TR/audio-eq-cookbook/) use Q = 1. Gain is 0–300% digital amplitude, with 100% as the initial setting. Changing gain or EQ enables a stereo-linked sample peak limiter at −1 dBFS with 5 ms lookahead and an 80 ms release time constant. Pure trims keep the original levels unless the limiter is requested. The display reports sample peaks and RMS. It does not measure true peak, perceived loudness or device output. A 300% signal is three times the amplitude before limiting. The app leaves system volume and headphone protection alone.

**Output** renders a separate Float32 WAV with the original rate and channel count, up to 2 GiB. It verifies all sample bytes after an independent decode. Switch A/B to compare original and copy at corresponding source positions. Switching pauses playback. You choose when to play. Save to Files or the library, drag or share. To compress the finished edit, save it in the library and choose **Convert or compress** on that copy. The shelf stores whole files and does not transfer project automation or source tags into new WAVs.

The Release Swift tests exercise impulse response, channel linking, over-range inputs, time parsing and boundary edits. The iPad test app checks ten generated native edits with planar readback, file preservation and actual UI actions. Device latency, energy use and Bluetooth output require physical tests.

A temporary result is marked as saved only after Files or the sound library confirms that exact copy. Closing an unsaved render asks for confirmation. Cancelling leaves the waveform, edits and WAV available. A share destination may already have copied a file, but the app cannot verify what the recipient kept. **Continue editing** returns to the settings for another render.

Dragging vertically over the waveform scrolls the page. A horizontal drag moves the closest boundary. Each completed change to the selection has one Undo step. The library checks an exported file's identity before copying, after staging and just before publication. A replacement cancels the add even when its byte count matches.

### Other transfers

In **Projects**, use the existing backup action for an editable project and **Share project backup** when the archive is ready. This includes original media. It can expose untrimmed material and is unencrypted. Use a rendered movie for a viewing copy. Review reports and keyboard profiles also have explicit export controls.

### Verification path

Run `swift test --filter AudioFilePlanTests` and the isolated iPad Creator fixture with `AudioFileInteractions`. It generates a local two-track video with different left and right diagnostic pulses, compares both complete outputs, checks ALAC, delayed mono PCM, original hashes, cancellation, occupied paths and missing track IDs. The UI scenario enters via keyboard and mixer, selects the second stream, changes formats and opens the system share sheet without sending a file. Real-device playback and third-party destinations need separate qualification.
