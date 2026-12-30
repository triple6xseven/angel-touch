# Activity widget

**In review.** The activity widget is an in-app control. It appears only when there is work or a result to inspect. The [isolated host adapter](../CreatorFixtures/Activity/Adapter/README.md) replaces stacked status rows on a test copy of Home, Projects and the editor. The owner of EditorView has the production handoff. No change to iOS system chrome is involved.

- Tap the mini widget or press **Shift–Command–U** to open the task list. The underlying editor remains interactive. Tap the count to cycle through updates. Pin a card to keep it in front. A warning badge still reflects issues elsewhere.
- Use the chevron to minimize the list. Tap the eye to hide the widget. Only a narrow edge handle stays visible, with a 46 pt hit area. Tap it or use the shortcut to reopen the list. These actions never discard a result or cancel work.
- Drag the pill, the edge handle or the list header. The position menu also works with a mouse, touch and VoiceOver. Six positions follow the window's safe area during rotation, split view and resize. Each scene restores only its position and visibility. At narrow widths and large text sizes, press the compact symbol for all details.
- Open the actual export or crop queue, pause an active crop, inspect a result, dismiss a notice or add prepared items. Confirmations for stopping a scan or discarding a result belong to the specific operation. A new task or different project invalidates them. Exclusive operations retain their original blocking controls.

Progress rings use the owner's measured count. Indeterminate work has no numeric percentage. A crop can be checked without yielding a new image. Interrupted Photos saves receive a warning without an automatic retry. Completion notices never imply that the current project matches a particular exported file.

## Integration and checks

The window calls `.activityDock(items:scope:blocked:shortcut:)`. The optional shortcut defaults to Shift–Command–U. A host with its own key dispatch can pass its preferred shortcut or nil. Descendant tools can use `EnvironmentValues.activityDockControls` to open or hide the same widget. The owner remains responsible for task routing, cancellation and comparing live identities. No media or project state is copied to scene storage.

Run `swift test --filter ActivityDock` and the adapter checks in the linked handoff. The separate ActivityFixture target builds a generated EditorView in its own application container and a resizable probe. Its iPad interaction tests cover the original Home, Projects and Fast crop routes, ongoing activity behind the overlay, keyboard return, pointer input, pinning, moving, stopping work, switching projects, narrow layouts and Russian accessibility sizes.

The test host also recognizes the shared workspace introduced in #54. It retains the original Batch Cutout control on Home, including when the widget is hidden. Live windows use one service owner and the editor's existing primary scene policy. The adapter checks these routes during source generation. Multiwindow behavior and Batch Cutout still require a mounted test on a matching native build.

The target is iOS 18 for iPhone and iPad. A resizable iPad window and an iOS app running on an Apple silicon Mac require separate acceptance. No native macOS target, background entitlement or system status-bar change is introduced.
