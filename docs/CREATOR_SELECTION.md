# Angel Touch · timeline sessions

Open the flag in either timeline layout. Mark the current clip, set IN and OUT separately, add or revise a colored note, or select whole clips on a track or across the working interval. Tapping with snap enabled chooses the nearest cut, playhead or marker within nine points of the tap. Ties prefer a marker. One-tick nudges bypass snap. OUT is exclusive. Regular player seeks still use the host's pending flag.

The default session belongs to the mounted timeline. Closing the workspace or switching layouts may clear its data. It writes no project fields. Marking a range does not select an export range. No track mix, lock, beat or persistence changes are implied.

## Integration for the editor owner

1. Hold a `TimelineEditSession` for one `workspaceEpoch` in the host, clear it on close/open, and pass `hostSession:` to every workspace. Drive the same binding on rotation and layout changes. The default local state covers hosts without this handoff.
2. Supply `applyBatch:` only when the editor can accept a full canonical history transaction. Guard the workspace epoch, current project equality, active operation and pending seek. Stage the current history by value, then call `try plan.apply(to: &staged)`. Prepare, save and replace once with `staged.current`, `plan.after.primaryID` and `preservingPlayhead: plan.after.playheadTick`. Install history and restore the session selection only after success. A stale plan, render error or collision must leave everything unchanged.
3. Associate before and after selection bookmarks with the same bounded history entry. Keep ordinary single edits, redo truncation and history eviction in sync. The plan's undo and redo adapters verify both neighboring projects. Restore the corresponding set of IDs, primary ID and seek tick after the successful host replacement.
4. The Debug fixture supplies a real ProjectHistory with capacity one to prove one batch, one Undo, one Redo. Batch controls stay absent in the shipping host pending the coordinated adapter. The fixture uses no editor storage.

## Checks

Run `swift test --filter TimelineSelectionTests` and `swift test --filter TimelineBatchEditPlanTests`. Generate the separate `creator-fixture.yml` project on macOS and run the CreatorInteractions scheme tests. Verify a collision, a transition crossing a move, a stale plan, a shortened project and a switch to an unrelated project. For device review include rotation, a very narrow clip and VoiceOver. Confirm older projects encode identically before and after notes.
