# Media details and tags

This change is in review on top of the timeline workbench. Use a clip’s context menu or select a clip, focus the keyboard and press **Shift+D**. The command can be pinned, run or reassigned in **Commands and shortcuts**. Restoring an older custom layout keeps its assignments. You may need to assign the new command yourself.

The sheet reads the **whole local original**. The title of a project, its timeline edits, the audio library’s search labels and the original media file are independent. Compare the changes, choose **Create verified copy**, then save the temporary file to Files, drag it or open the system share sheet. Closing asks for confirmation until Files or the sound library has confirmed the copy. A share sheet can hand off a copy, but the receiving app controls what happens to it. Nothing is sent automatically.

## Sound library

Press **L**, open the menu beside a recording, then choose **File metadata**. **Library name and tags** controls the local catalogue used for searching and filtering. **File metadata** edits embedded tags on a new file. Either command works without inserting the sound into a project.

Eligible WAV and M4A results from a project or a library recording can go directly to **Add to sound library**. The app suggests the edited title if it fits the naming rules. Otherwise it suggests a recognizable name with a suffix. The original, its favorite and its search terms stay as they were. A new copy starts without library search tags. If you remove the new entry from the nested library, the temporary copy can be saved again. The Files confirmation is independent.

A library inspection pins the sound, checks the complete SHA-256 digest and records the current item revision. A rename followed by another rename back to the same label still invalidates an open editor. The app checks the receipt after asynchronous work and before publishing the verified result. A file replacement at any of the three library checkpoints stops the add. The project-original cache keeps its original path restrictions.

`SoundTagProof.run()` uses a WAV and M4A in an isolated library, compares decoded streams and hashes, reopens both records and tries a stale revision, a removed source, a replaced temporary output, a duplicate and a legacy WAV that should stay read only. The iPad suite in `SoundTagInteractions` checks saving, restarting, nested removal, retry and English and Russian discard controls.

## Supported changes

| Source | Editable group | Limits |
| --- | --- | --- |
| JPEG | IPTC IIM in Photoshop APP13. Object name, byline, caption and copyright | 64, 32, 2,000 and 128 UTF-8 bytes respectively. Single 8-bit baseline or progressive photo up to 32 MiB. No multi-picture extensions, attached payloads, JUMBF or linked IPTC digest. |
| WAV | RIFF LIST/INFO title, artist, product (album), genre, date, comment and copyright | PCM 8/16/24/32 or float32, including compatible extensible formats. One data chunk, one or zero INFO lists, up to 2 GiB. Legacy non-UTF-8 software can misread Unicode. |
| MP4 and M4A | iTunes-style ilst title, artist, album, genre, date, comment and copyright | Self-contained conventional tracks, one media extent, movie header up to 8 MiB, file up to 2 GiB. Moving a growing or shrinking front index to the end preserves sample offsets but can increase size and delay streaming startup. |

Dates in the editable group are text tags. The clock of the recording and filesystem dates have separate meanings. WAV and ISO text fields take up to 400 UTF-8 bytes each, with 2,000 for the comment. Empty values remove a field in that group. The editor rejects unsupported structures, ambiguous existing values, unsafe paths and unsupported encodings. Unavailable edits remain read only. The system can still show technical and common tags for other imported formats, including compatible PNG, HEIC, MOV and MP3 originals.

The app reads a limited set of [Image I/O properties](https://developer.apple.com/documentation/imageio/cgimagesourcecopypropertiesatindex(_:_:_:)) and [AVFoundation metadata](https://developer.apple.com/documentation/avfoundation/retrieving-media-metadata). Read-only system values can differ from the editable group. Location detection is best effort. The app shows a warning for recognized location fields without displaying their coordinates. **This is not a privacy scrubber.** EXIF, XMP, GPS, QuickTime, artwork, BWF, other private fields and embedded previews may survive the copy. A matching title in another group may still take precedence in some players.

## Integrity and tests

Only immutable staged sources pass the app’s identity check. The writer streams through file descriptors, rejects links and never overwrites an existing destination. It reopens the logical layout and compares unchanged ranges byte for byte before the app checks system image or track parameters and the requested tags again. Changing projects or cancelling invalidates the pending action. Tests use synthetic inputs only.

- The separate Linux workflow runs Swift tests and uses Pillow and FFmpeg to read tags and compare decoded pixels, decoded audio and compressed streams where applicable. Inputs include baseline and progressive JPEG, five WAV encodings, MP4 and M4A with the index in either position. A negative control hands the checker an unchanged file.
- The independent iPad app tests real key input, the Russian photo limit, a read-only PNG and a WAV export. The native proof compares decoded data, the original and a replaced-file control. These tests are separate from physical iPhone, split-window and external share-provider acceptance.
- The fixture’s silent AAC and red video are generated by the commands in `CreatorFixtures/Host/MediaDetailsSamples.swift`. They are outside the shipping target.
