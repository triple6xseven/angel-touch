# Audio Timeline · source levels and mix controls

## Editing a clip

Display the source waveform from the timeline toolbar or the command button’s context menu. A brighter trace shows RMS, with the peaks around it. The scale runs from −60 to 0 dBFS. A measured silent segment is a continuous line. Dots identify areas without a reliable measurement. Very narrow clips wait until zoomed in. The visualization follows the original before gain. A muted clip can still show its original waveform.

Choose **Audio → Mix** to adjust the selected forward audio or video clip. The solid line previews the proposed gain, with the saved envelope shown as a dashed line when it differs. Drag either arrow or use the plus and minus controls. Switch on **Fine adjustment** to move an endpoint by a single source tick. A saved envelope can extend beyond a trim. Review the inherited curve before deciding to use the clip’s own boundaries.

Tap the number button beside the volume or either fade to enter a value from the on-screen or physical keyboard.

| Unit | Input | What the preview shows |
| --- | --- | --- |
| Percent | Whole 0–100 | Stored gain and its equivalent dB, with 0 for mute |
| dB | −40 to 0, up to two decimals | Nearest whole percentage and resulting gain. For example, −6 dB gives 50% and approximately −6.02 dB |
| Ticks | Whole ticks up to the remaining clip duration | Source ticks on the 600 Hz clock |
| Seconds | Up to six decimals with a dot or comma | Nearest source tick after checking the exact limit. For example, 0.25 gives 150 ticks |

**Use value** changes the draft. **Cancel** in the mixer discards that draft. **Apply** sends the three canonical values to the editor once. Check the mix in playback and export. The panel never changes a source file. The editor keeps its existing history and stale-selection checks.

## Implementation and limits

- The workspace uses the presentation index to expose intersecting clip ranges. The passive drawing surface covers the visible part of each clip. The source-to-timeline conversion uses the clip’s existing time map, including trims, repeats and rate boundaries. Fade lengths stay in source time. Playback durations can differ.
- AVAssetReader reads the first audio track of an imported local original. It requests interleaved signed 16-bit PCM, computes peaks and RMS incrementally and discards the raw buffers. Reader time ranges include up to one tick of context per edge. Only sample timestamps inside the exact half-open measurement window count.
- For each visible strip, at most 32 tiles with up to 256 bins each request at most 90 seconds of source time including context. Long views show separated samples and keep gaps visible. Zoom in to inspect another interval. Actual codec pre-roll, seek cost and hardware memory use vary.
- At most two decoders run at once. In-flight duplicates and other visible clips wait with cancellable backoff. The cache keeps up to 128 tiles in memory. Its key combines local file identity, source interval, bin size and version. The original is checked before accepting a hit and again after reading. The workspace stops requesting data when inactive.
- A file without audio has no trace. Missing segments, unrecognized timing, unreadable originals and failed spans remain unmeasured. Photos and reverse playback have no source trace. No provider fetch, pitch changes, automatic normalization, track effects or new mix format.

## Verification

Run the WaveformEnvelopeTests, WaveformFadePlanTests and WaveformMixInputTests suites in EditingCore. Use the CreatorFixture scheme on an iPhone Simulator with the AudioInteractions class. The fixture generates diagnostic media, verifies real PCM, a delayed track, duplicate and cancelled reads, source integrity, and actual requests from a mounted timeline. It also exercises toggling, both handles, cancellation, mute, a one-tick adjustment, numeric entry, and inherited envelopes.

For a physical pass, use the same local project on an iPhone in landscape and an iPad. Zoom and scroll across cuts and speed changes, edit a quarter-second fade, rotate, undo, redo, export, and compare the result with playback. Measure memory, time to the first trace, dropped frames and thermal state separately. The desktop and Simulator checks do not provide those device measurements.
