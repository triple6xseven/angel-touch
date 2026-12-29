# Editor host handoff

The isolated activity target substitutes a generated copy for `App/EditorView.swift`. Run from the repository root in a fresh checkout. The generator refuses to overwrite an existing file.

```sh
python3 -B CreatorFixtures/Activity/Adapter/test_make_host.py
python3 -B CreatorFixtures/Activity/Adapter/make_host.py --out build/ActivityFixture/EditorView.swift
git diff --exit-code -- App/EditorView.swift
xcodegen generate --spec creator-activity.yml
```

The ignored copy defines `ActivityFixtureWorkspace`, owned once by the fixture app. On the original host it presents `EditorView()`. For the shared workspace introduced in #54, it creates one lazy `EditorWorkspaceServices` and passes it to `EditorWorkspaceScene`. The scene still chooses the primary window. Opening only the resize probe leaves these services uninitialized.

The adapter retains the exact Home batch tile inside the original safe area and leaves `OptionalBatchLifecycle` attached to the editor. After setting that tile aside, it checks both regions being removed against their hashes on `a7cb738`. A changed control, incomplete scene contract or missing Debug anchor stops generation. Reconcile those routes with the host owner before changing any expected hash.

To check compatibility with another local revision without switching branches or writing a generated file, substitute its commit below. This checks source generation only. Build the fixture against matching application files and the matching EditingCore package for native verification.

```sh
git show f2a1be2:App/EditorView.swift | python3 -B -c '
import sys
from CreatorFixtures.Activity.Adapter import make_host as host
source = sys.stdin.read()
result = host.render(source, host.TEMPLATE.read_text(encoding="utf-8"))
assert result.count("batchStatus") == source.count("batchStatus")
assert result.count(".activityDock(") == 1
'
```

## Production integration for the EditorView owner

1. Expose `fileprivate var activityScanID: UUID? { scanToken }` on the existing private `CutDesk`. Add `let activityID = UUID()` to its transient `CropReview` so repeating the same crop creates a new confirmation identity.
2. Place [the adapter](Host.swift.inc) inside `EditorView` in place of the old scan-strip helpers. Remove the `scanStrip(compact: phoneLandscape)` call.
3. Replace the old export, fast crop and notice rows with `.activityDock(items: activityItems, scope: desk.workspaceEpoch, blocked: desk.busy != nil)`. Keep the batch tile and its Home visibility condition where available. Leave the subsequent blocking overlay, sheet presenters, foreground lifecycle and existing task ownership intact.

Check the Home → Projects → Home route, Fast crop and background exports. Hide and restore the widget during work. Verify confirmations expire after a new scan, pending import, crop or project. Results and notices must survive a collapse. An exclusive operation keeps its own cancel controls. On shared workspaces, check that Batch Cutout remains available while the widget is hidden and that opening a second window preserves the primary scene.

The generated Debug fixture alone seeds a notice and a crop issue with `--activity-live`. Keep that launch hook out of the production host.
