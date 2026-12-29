# Extract the original audio

Choose a video in the timeline and press **Shift–E** with keyboard focus. You can also use its context menu, **Commands and shortcuts**, or the **Extract original audio** button in **Audio mix**. These paths open the same local track picker. Change the shortcut in the command palette. Existing shortcut maps keep their assignments.

1. Choose a numbered audio track. The picker shows a language when the source provides one. The native track ID controls extraction even when two streams share the same format or name.
2. Choose a format and press **Extract audio**. Extraction uses the complete original recording, including material outside the trimmed clip. Volume, fade, reverse, timeline edits and video-only lead-in are excluded. Use the existing timeline audio export for the edited mix.
3. Listen to the result, drag it to another app, tap **Save to Files**, or use **Share audio**. The system shows installed destinations that accept the file. Saving to a local folder keeps the workflow offline. Sending to a network service is your choice in the share sheet. Recipients get a copy. No address, recipient or destination is preselected.

### What gets verified

- **Original packets · M4A** uses a pass-through reader and writer for supported AAC-LC and Apple Lossless tracks. After writing, both files are read again. Packet sizes, order, bytes, timing, audible trim, format and track duration must agree. Copying AAC retains the source's existing compression. A new container has different file bytes.
- **32-bit float · WAV** writes the decoded mono or stereo samples at the source rate. The app verifies the RIFF header and the full PCM digest after reopening the file. The result can be much larger. It cannot restore information previously removed from a lossy source.
- **Limits** include 64 audio tracks per video, native rates of 8–192 kHz, a 2 GiB output ceiling, one active extraction per process, and local staged videos. Unreadable files, absent audio, protection, ambiguous format changes, unsupported edits and incompatible codecs fail closed. No automatic re-encoding, downmix or upload. Availability can vary with the installed Apple frameworks.

The result is a temporary file with a neutral name. Save a copy before closing. A 16-entry in-memory list permits repeat sharing of matching verified results while those temporary files survive. Original and result identities are checked at publication. The app checks the result again on transfer. Changing a source invalidates reuse. A failed operation cleans only its own unpublished output. Published files remain in the system temporary directory for active share providers.

### Other transfers

In **Projects**, use the existing backup action for an editable project and **Share project backup** when the archive is ready. This includes original media. It can expose untrimmed material and is unencrypted. Use a rendered movie for a viewing copy. Review reports and keyboard profiles also have explicit export controls.

### Verification path

Run `swift test --filter AudioFilePlanTests` and the isolated iPad Creator fixture with `AudioFileInteractions`. It generates a local two-track video with different left and right diagnostic pulses, compares both complete outputs, checks ALAC, delayed mono PCM, original hashes, cancellation, occupied paths and missing track IDs. The UI scenario enters via keyboard and mixer, selects the second stream, changes formats and opens the system share sheet without sending a file. Real-device playback and third-party destinations need separate qualification.
