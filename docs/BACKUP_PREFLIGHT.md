# Editable backup check

**Proposed host handoff · 29 December 2026.** This module is isolated from the editor and archive writer. Build 161 has no preflight screen. It makes no storage or document format changes.

## What the check measures

The read-only worker takes one immutable `Project` and the title the writer will actually receive. It uses [PortableDraftManifest](../Sources/EditingCore/PortableDraft.swift) for title, envelope and archive validation. The exact JSON byte count uses the same default encoder. The result includes every imported asset, even those with no clip. Duplicating a draft preserves these IDs.

| Boundary | Accepted | Refused |
| --- | --- | --- |
| Original count | 512 | 513, before any metadata lookup |
| Combined original bytes | 4,294,967,296 | 4,294,967,297 |
| Manifest bytes | 8,388,608 | 8,388,609 |

The full file includes framing, the manifest and checksums beyond the media payload. A nil measurement means it was skipped, failed or overflowed. When the individually encoded assets and clips already exceed the manifest limit, the result records the overrun and avoids allocating a full JSON envelope. Empty files, missing files, unsafe paths and unavailable measurements are separate failures. Only a complete report can authorize the next check.

The trusted prefix comes from Application Support. Each child directory in `ZXC-Media/<UUID>/original` is opened relative to its parent with no link traversal. Only regular-file metadata is queried for the final basename. The probe never requests a provider download, creates a directory or reads media bytes. Keep this layout in step with [MediaPipeline](../App/MediaPipeline.swift). Its current URL helper creates directories, so using it during inspection would mutate storage. A later host change should expose one canonical noncreating resolver.

## Integration for the editor owner

1. On explicit **Create project backup**, obtain a trusted snapshot of the chosen draft on a worker. Refuse linked documents and title sidecars. Keep the draft ID, revision, exact title and project together. Present the panel keyed to that revision.
2. On confirmation, verify the workspace, draft ID, revision and title still match. If anything changed, discard the report and inspect the new snapshot. Never apply the old callback to the active editor.
3. Run the existing archive writer with that same validated snapshot only after checking destination availability and space. Recheck source identity and size at open, including directory and leaf links. The current writer requires its own separate safety review. A successful preflight cannot guarantee free space, stable bytes, decodability, transfer success or restoration.
4. Keep editing and movie output available on failure. Suggest a separate project using only needed media. Never prune originals. A rendered movie does not preserve the editable project.

```swift
NavigationStack {
    BackupPreflightPanel(project: snapshot.project, title: snapshot.title) {
        owner.confirmBackup(of: snapshot)
    }
}
.id(snapshot.revision)
```

The example is a host contract. `snapshot` and `owner` stand for the editor's approved snapshot and operation coordinator. No second archive writer is provided.

For distribution, coordinate the app privacy manifest with the owner. Review the [Apple file metadata reason](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) C617.1 for the app-container size check via `fstatat` in `NSPrivacyAccessedAPICategoryFileTimestamp`. This module has no permission to inspect unrelated locations.

## Verification

Run `swift test --filter BackupPreflightTests`. For iOS, generate `xcodegen generate --spec creator-backup.yml` and run the BackupFixture test scheme on an iPhone Simulator. The tests compare the real JSON encoder at the limit and one byte over, validate exact archive length, retain a valid 513-asset project, and reject links to the original and a containing folder. The Debug preview **Backup limits** mounts `BackupPreflightFixture`. Change **Synthetic sizes** between each pair and the unknown case. The fixture uses synthetic lengths and serializes real project values, including 8,192 valid cues for the manifest boundary. It creates no personal media or archive.

The fixture embeds the actual panel, including the confirmation and retry controls. For a mounted test, use the Debug host with `BackupPreflightFixture()`. Wait for `backup.preflight.result`, tap `backup.preflight.continue` for the initial 512-original case and verify the control becomes disabled. Tap `backup.preflight.retry` to request a fresh check. Use `backup.fixture.next` to cycle through 513 originals, 4 GiB, one extra byte, 8 MiB, one extra byte of manifest and unknown size. Each refusal removes the continue button. Swipe up if necessary to reveal `backup.preflight.issue.originalCount`, `backup.preflight.issue.payload`, `backup.preflight.issue.manifest` or `backup.preflight.issue.unknown`. The confirmation counter in the header records callbacks without writing any files.

Repeat with a disposable project on an Apple device. Test cancellation, locking the device, swapping drafts with the same duration, relaunch during backup and a replaced original between confirmation and transfer. Compare project and original bytes before and after each refusal.

## Recovery contract for the storage owner

These follow-up changes belong to the archive and workspace owners. They are outside the read-only module.

- **Backup.** Journal a unique operation ID, private staging identity, verified counts and intended destination. Write and synchronize the private file, verify framing and checksums, then publish once without overwriting. On launch, accept only the recorded verified output. Retry from an immutable snapshot when necessary.
- **Restore.** Journal the fresh media IDs and draft ID before import. Validate digests and the prepared composition before publishing the document last. A retry finding the exact published ID and matching bytes can finish bookkeeping without importing again. If publication is uncertain, retain files and ask for review. Never infer ownership from a filename prefix.
- **Delete.** Persist the intent and document identity before staging the title. If the matching document remains, restore its staged title only when its original slot is empty. If deletion is confirmed, clean only the recorded sidecar for that operation. A different file at the same path or any link requires review. Leave shared originals untouched.
- **Fault injection.** Interrupt after every journal, write, synchronization, move and unlink. Recover twice. Assert the second recovery changes nothing, unrelated projects survive and original bytes still match. Reject link substitution and ambiguous ownership at every stage.
