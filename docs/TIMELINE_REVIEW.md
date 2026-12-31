# Review a cut

Open **Commands and shortcuts → Review timeline**, or press **Shift–R** with timeline focus. Change the key in the same palette. An older saved layout keeps its assignments, including any previous use of Shift–R. Assign a key explicitly if this command is blank.

- **Gaps** shows intervals with no video or photo on any lane. A covering shot on another track fills the interval. Sound may continue. A transparent layer or a black frame still counts as a picture clip.
- **Short shots** checks the playback duration of each picture clip. Choose a limit between 1/30 and one second. A 19-tick shot can straddle a 30 fps grid position or fall entirely between positions. Check the exact tick range beside the count.
- **Reused video** shows two edits that overlap the same source interval of one imported video. Compare A and B on the timeline. Speed, reverse, framing and effects can change what each use shows. Two instances may skip different samples. Importing the same file twice as separate assets keeps them separate.

Use **Show on timeline** to go to an interval or **Set IN/OUT** to replace both working marks together. The second boundary is exclusive. Neither changes project history. A skipped source interval links to the whole clip and has no range button. **Touching IN/OUT** filters the list and the CSV by intersection. A matching pair keeps both positions even when one is outside the working range.

## Share a report intentionally

The export button writes a UTF-8 CSV through Files. Pick a local destination to stay offline. All three checks are included with the current duration threshold and range filter. The CSV omits filenames, paths, draft identifiers, clip identifiers and notes. Treat timing information as private. No file is written until the destination is chosen in Files.

The tick columns carry exact 600 Hz boundaries. Timecode uses the 30 fps composition grid. A track value follows the project track index. Empty track fields denote intervals without a picture. The location token `clip_without_sample` marks a whole-clip fallback for a skipped source interval. A report above 16 MiB fails without a partial result.

## Implementation and qualification

The check reuses the visible timeline's immutable presentation index. It unions picture coverage, then sweeps each video's uses in source order. One previously overlapping use with the farthest end witnesses each overlap. A sequence of 8,192 identical uses gives 8,191 comparisons. The tool does not enumerate every possible pair or inspect pixels. Each pair's source intersection is mapped back through both time maps by searching the sampled ticks. A changed project invalidates the open review. No media reader, external service or additional player runs for this check.

Run `swift test --filter TimelineReviewTests`. The iPad Creator fixture exercises the actual command, scope filter, IN/OUT and navigation, plus Russian labels. Its separate playback case uses a generated recording and a single AVPlayer. It measures the settled clock after keyboard input and pointer gestures, checks play/pause and text focus, then verifies removal of the imported test media. The fixture's simulator results are separate from physical keyboard, Bluetooth, pointer and performance qualification.
