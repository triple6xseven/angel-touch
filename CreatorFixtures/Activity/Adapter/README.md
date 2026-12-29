# Editor host handoff

The isolated activity target substitutes a generated copy for `App/EditorView.swift`. Run from the repository root with a fresh path.

```sh
python3 CreatorFixtures/Activity/Adapter/make_host.py --out build/ActivityFixture/EditorView.swift
```

The generated file stays in the ignored build directory. Two region hashes protect the existing controls on `a7cb738`. If a region changes, reconcile its routes before updating the hash. In particular, preserve the batch tile, lifecycle callbacks and primary-scene policy from #54.

## Production integration for the EditorView owner

1. Expose `fileprivate var activityScanID: UUID? { scanToken }` on the existing private `CutDesk`. Add `let activityID = UUID()` to its transient `CropReview` so repeating the same crop creates a new confirmation identity.
2. Place [the adapter](Host.swift.inc) inside `EditorView` in place of the old scan-strip helpers. Remove the `scanStrip(compact: phoneLandscape)` call.
3. Replace only the top status inset with `.activityDock(items: activityItems, scope: desk.workspaceEpoch, blocked: desk.busy != nil)`. Leave the subsequent blocking overlay, sheet presenters, foreground lifecycle and existing task ownership intact.

Check the Home → Projects → Home route, Fast crop and background exports. Hide and restore the widget during work. Verify confirmations expire after a new scan, pending import, crop or project. Results and notices must survive a collapse. An exclusive operation keeps its own cancel controls.

The generated Debug fixture alone seeds a notice and a crop issue with `--activity-live`. Keep that launch hook out of the production host.
