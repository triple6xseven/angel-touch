# Floating task widget

The regular Workspace tasks tray remains available. Enable **Floating task widget** in that tray to show a movable in-app display without resizing the preview or timeline. This preference defaults to off.

- Tap the mini widget to see tasks; minimize, hide or restore it without cancelling work or discarding a result.
- Drag the widget or choose a position from its move menu. The safe-area layout follows window size and orientation.
- Open existing export and crop queues, review a completed scan, or inspect a prepared import. Destructive task actions have a separate confirmation and are bound to the exact live operation.
- Task ownership remains in the editor and queue controllers. The widget stores position and visibility, not project media or operation data. The standard tray still provides access to all notices.

Progress is determinate only when the owner reports a valid count. A Photos save with an unknown outcome is not shown as a successful save.

## Verification

EditingCore tests cover priority, scope and identity changes, crop status, and safe-area geometry. The iOS UI gate `testNativeOptionalTaskDockKeepsEditorGeometryAndNotice` exercises the shipping editor: toggle on, open, hide/restore a live notice, dismiss it, compare control frames and turn off. Native execution is required before release; this test does not measure physical-device responsiveness.
