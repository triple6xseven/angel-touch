# Angel Touch · keyboard, mouse and touch editing

Open the timeline's ⌘ button for **Commands and shortcuts**. Type a command name or key into search. Tap the command to run it, or tap the key cap to change the binding. **Record from keyboard** listens for a chord only in the assignment sheet. The on-screen picker works without hardware. A conflict names the other command before reassignment. Removing a shortcut leaves the command accessible by touch. Restore one command or reset the complete layout. The app stores the map locally, separately from any draft or source.

Connect a keyboard, mouse or trackpad through the operating system. There is no Bluetooth scanning, account or pairing permission inside the app. Tap the keyboard icon to the left of the ruler to focus timeline shortcuts. Escape releases timeline focus and discards buffered arrow steps. Text fields, shortcut recording and sheets handle Escape independently. Keyboard layouts, OS-reserved combinations, full keyboard access and pointer support vary by device. A physical acceptance pass is required before claiming wireless device compatibility.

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
| [Media details and tags](MEDIA_DETAILS.md), save a new copy | ⇧D |
| [Extract original audio](AUDIO_FILES.md) from the selected video | ⇧E |
| [Sound library](AUDIO_FILES.md#sound-library) | L |
| Edit the window layout | ⇧U |
| Cycle through tool sets | ⇧T |
| Hide or restore timeline controls | ⇧H |
| Pin or unpin the navigator on a wide window, open the list on a narrow window | ⇧B |
| Commands and shortcuts | ⇧/ |

## Profiles and recovery

Choose **Keyboard profiles** in Commands and shortcuts. Name the active layout, then save it to this device. Keep up to 12 layouts. Tap a name for a list of changes, including commands about to lose a shortcut. Applying a layout keeps one previous layout for a quick switch back. A single-key change or individual reset still requires confirmation if it would transfer an occupied key.

Use the ellipsis beside a saved profile to export a small JSON file or delete the saved copy. Deleting a copy leaves the active shortcuts in place. Import from Files checks the format, key choices and conflicts before showing the preview. Saving and applying an import are separate actions. Files contains any document providers enabled on the device. Pick a local folder to keep the transfer entirely offline. The JSON contains the profile name and bindings only.

Stale changes from another window are rejected. If an active layout is damaged or from a newer format, the editor uses defaults for the session and prevents edits to the file. Try Reload first. **Back up and restore defaults** explicitly preserves the original bytes in a separate recovery file in the app's local support directory. Access errors, links and oversized inputs cannot be repaired through that button. An unreadable profile library stays intact.

## Set up the timeline for this window

Open **Timeline layout** at the right edge. **Commands and shortcuts** stays at the left edge while you scroll the tools. Long-press or right-click the layout button to switch sets quickly. Help text on each command reflects the active shortcut. The control shows the selected count when space allows. Its accessibility value includes the marked range and navigator state.

Choose **Editing**, **Markers**, **Audio**, **Review** or **My tools**. In **Choose and order tools**, keep one to eight commands and move them up or down. Return to the layout sheet and tap **Done**. Cancel or swipe away to discard the draft. Changing the first tools retains access to the other common controls. The window remembers the arrangement via scene restoration. A new window can use a different tool set. A shortcut change still applies to all windows. Older saved layouts keep previously assigned keys.

**Pin clips and gaps** places the existing indexed list beside the timeline at widths of at least 740 points, or 920 with accessibility text sizes. Choose an entry without closing the list. Use the segmented picker or **B** to switch between clips and gaps while pinned. Pinning uses horizontal space within the timeline. Narrow the window and the full-width timeline returns. Widen it again and the navigator returns. The manual pin is separate from selecting clips. The host still controls playback, presentation of projects and changes to media.

**Hide tools** gives the current workspace more height by hiding the controls, the jog strip, the pinned panel and the hint. Tap the button in the ruler's left corner or use **⇧H** to restore them. The hide state is temporary. Neither hiding nor switching sets changes the selection, marker notes, work range or zoom. The optional compact track setting applies to regular layouts with standard text sizes. The timeline restores an offscreen selected clip when its interval moves with the same clip ID, including on Undo and Redo. Its playhead rounds to the same nearest 600 Hz tick as Split.

The next per-sequence working-tools qualification keeps marker notes, IN/OUT and ruler snap separately while a project remains open. Switching sequences does not preserve a hidden clip selection or an unfinished snap, and duplicating a sequence does not copy the notes. An unrelated replacement or removal invalidates the parked state; a shortened inactive sequence drops out-of-range boundaries. Normal sequence switching also restores its last settled paused playhead (clamped to the current duration); closing the project clears both notes and playhead memory. This changes neither the saved project nor its export. Portable regressions cover switching, inactive edits, duplicate, removal and reopen; the native sequence fixture must also pass before release.

The **iPad interaction fixture** exercises a 274-point pane, full width, a larger text setting, Russian controls, focus and restore, a moved clip at 64×, pointer clicks and keyboard control. Physical iPad, iPhone and the iPad app running on a Mac still need device checks. These changes do not create a native macOS target or change the project's window policy.

## Work on a single highlighted clip

Press **V** and pick one clip to work on it without changing the project's primary clip. Jump to its bounds with **[** and **]**, mark its span, fit it, inspect its media using **Shift+D**, or extract a video's original sound with **Shift+E**. These commands require exactly one highlighted clip. With no selection or several clips, the old primary is never substituted. **D** exits the group and restores single-clip targeting. Undo and Redo keep their existing primary bookmark.

Use a secondary click, long press or VoiceOver actions on a row in **Clips and gaps** for the same clip commands. This includes one-frame clips too narrow to show a separate button on a dense timeline. The menu acts on the row even if another clip is active. Opening an original from the list dismisses the list first. A changed project invalidates pending requests.

With tools hidden, the restore button shows keyboard focus and the group count. A secondary click can toggle focus or end grouping. Escape releases focus. The ruler and jog dial announce the settled 30 fps timecode and any subframe ticks, and indicate a pending seek.

## Find a shot again

Search local filenames, captions or effect names, or filter by lane, media and edit type. **Same file** finds repetitions. **Match frame** projects a source tick through each clip's time map, excluding skipped samples and clips trimmed past it. It reports project positions on the existing clock. It does not claim that a decoded picture exists at every tick.

Use **Go to timecode** with a 30 fps non-drop timestamp, digits, seconds, frames or ticks. For instance, 0112 is 1 second and 12 composition steps. A plus or minus sign moves relative to the captured position. Check the target before committing. A subframe remainder stays visible.

## Pointer and device checks

- Over **Jog**, drag horizontally or use the wheel. Hold Shift to step by five or Command to zoom. Right-click for additional steps. Right-click or long-press a clip to mark, frame or select it.
- In the separate iPad fixture test keyboard focus, a typed timecode, pointer scrolling, a context menu, remapping and relaunch. Check that the ordinary editing shortcuts do not fire inside a text field.
- On actual iPad and iPhone, test a wired keyboard, a paired Bluetooth keyboard, an external mouse and a trackpad. Try US and Russian layouts, crossing a cut while a seek is in progress, opening a second project and reconnecting hardware. Verify VoiceOver navigation with shortcuts enabled and disabled. Measure seek response and memory independently of Simulator tests.
- Undoable batch edits require the host adapter in [the session contract](CREATOR_SELECTION.md). Commands that would require unavailable host callbacks are absent from this layout. No source modification occurs from selecting, searching or marking.
