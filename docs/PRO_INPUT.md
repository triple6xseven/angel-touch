# Angel Touch · keyboard, mouse and touch editing

Open the timeline's ⌘ button for **Commands and shortcuts**. Type a command name or key into search. Tap the command to run it, or tap the key cap to change the binding. **Record from keyboard** listens for a chord only in the assignment sheet. The on-screen picker works without hardware. A conflict names the other command before reassignment. Removing a shortcut leaves the command accessible by touch. Restore one command or reset the complete layout. The app stores the map locally, separately from any draft or source.

Connect a keyboard, mouse or trackpad through the operating system. There is no Bluetooth scanning, account or pairing permission inside the app. Tap the keyboard icon to the left of the ruler to focus timeline shortcuts. Escape releases focus. The editor yields to text fields and sheets. Keyboard layouts, OS-reserved combinations, full keyboard access and pointer support vary by device. A physical acceptance pass is required before claiming wireless device compatibility.

| Action | Default shortcut |
| --- | --- |
| Play or pause, pause | Space, K |
| Move one 30 fps grid step | ← or → |
| Move one second | ⇧← or ⇧→ |
| Previous or next cut | ↑ or ↓ |
| Timeline start or end | ⌘← or ⌘→ |
| Selected clip boundaries | [ or ] |
| Zoom out, in, fit, focus on clip | −, =, backslash, Z |
| Show the jog strip | J |
| Mark IN, OUT, entire clip | I, O, X |
| Go to IN or OUT, clear range | ⇧I, ⇧O, ⌥X |
| Add marker, next or previous marker | M, ⇧M, ⌥⇧M |
| Snap, select range, select track | S, R, T |
| Multiple selection, finish selecting | V, D |
| Find in timeline, enter timecode, browse clips and gaps | ⌘F, G, B |
| [Review timeline](TIMELINE_REVIEW.md), compare two uses, inspect gaps | ⇧R |
| [Extract original audio](AUDIO_FILES.md) from the selected video | ⇧E |
| [Sound library](AUDIO_FILES.md#sound-library) | L |
| Commands and shortcuts | ⇧/ |

## Profiles and recovery

Choose **Keyboard profiles** in Commands and shortcuts. Name the active layout, then save it to this device. Keep up to 12 layouts. Tap a name for a list of changes, including commands about to lose a shortcut. Applying a layout keeps one previous layout for a quick switch back. A single-key change or individual reset still requires confirmation if it would transfer an occupied key.

Use the ellipsis beside a saved profile to export a small JSON file or delete the saved copy. Deleting a copy leaves the active shortcuts in place. Import from Files checks the format, key choices and conflicts before showing the preview. Saving and applying an import are separate actions. Files contains any document providers enabled on the device. Pick a local folder to keep the transfer entirely offline. The JSON contains the profile name and bindings only.

Stale changes from another window are rejected. If an active layout is damaged or from a newer format, the editor uses defaults for the session and prevents edits to the file. Try Reload first. **Back up and restore defaults** explicitly preserves the original bytes in a separate recovery file in the app's local support directory. Access errors, links and oversized inputs cannot be repaired through that button. An unreadable profile library stays intact.

## Find a shot again

Search local filenames, captions or effect names, or filter by lane, media and edit type. **Same file** finds repetitions. **Match frame** projects a source tick through each clip's time map, excluding skipped samples and clips trimmed past it. It reports project positions on the existing clock. It does not claim that a decoded picture exists at every tick.

Use **Go to timecode** with a 30 fps non-drop timestamp, digits, seconds, frames or ticks. For instance, 0112 is 1 second and 12 composition steps. A plus or minus sign moves relative to the captured position. Check the target before committing. A subframe remainder stays visible.

## Pointer and device checks

- Over **Jog**, drag horizontally or use the wheel. Hold Shift to step by five or Command to zoom. Right-click for additional steps. Right-click or long-press a clip to mark, frame or select it.
- In the separate iPad fixture test keyboard focus, a typed timecode, pointer scrolling, a context menu, remapping and relaunch. Check that the ordinary editing shortcuts do not fire inside a text field.
- On actual iPad and iPhone, test a wired keyboard, a paired Bluetooth keyboard, an external mouse and a trackpad. Try US and Russian layouts, crossing a cut while a seek is in progress, opening a second project and reconnecting hardware. Verify VoiceOver navigation with shortcuts enabled and disabled. Measure seek response and memory independently of Simulator tests.
- Undoable batch edits require the host adapter in [the session contract](CREATOR_SELECTION.md). Commands that would require unavailable host callbacks are absent from this layout. No source modification occurs from selecting, searching or marking.
