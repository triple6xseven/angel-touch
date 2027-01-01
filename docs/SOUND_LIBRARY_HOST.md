# Add to timeline from the sound library

**Production integration:** the sequence-aware host and real independent audio copy were qualified in [build 288](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-288) and [build 295](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-295). The following original handoff notes document the intended contract; see the current `EditorView.swift` for the integrated version. Only the owner of [EditorView.swift](../App/EditorView.swift) can wire its private `CutDesk`. The import helpers match in [the library base](https://github.com/triple6xseven/angel-touch/blob/c573654c9433d64d3924a587ee02320d6dbe447c/App/EditorView.swift#L684-L729), [#69](https://github.com/triple6xseven/angel-touch/blob/f7b8856c7a973eafee823fec41d9509e1ee61638/App/EditorView.swift#L708-L753) and [#57](https://github.com/triple6xseven/angel-touch/blob/7fd62f4ed47f7b3651b55c425b16c63ffbf6a966/App/EditorView.swift#L685-L730). The fixture uses `ImportBatch` and `ProjectHistory`. In production, the existing `append` calls `commit` once and preserves the host's history, including `TimelineWorkspaceHistory` in #69.

## Host contract

Place this property inside `EditorView`. Apply `.environment(\.soundShelfInsertion, soundInsertion)` outside the presenting view's sheet modifiers, covering the timeline and the mixer. Without a project the action is unavailable.

```swift
@MainActor private var soundInsertion: SoundShelfInsertion? {
    guard desk.isProjectOpen else { return nil }
    let epoch = desk.workspaceEpoch
    return SoundShelfInsertion { [weak host = desk] url in
        guard let host else { throw CancellationError() }
        try await host.importShelfSound(url, epoch: epoch)
    }
}
```

Place the following method beside `importStudioPhoto` inside `CutDesk`. The existing `run` serializes edits, pauses playback and cancels work on close. It handles errors internally, so return the actual outcome to the sheet.

```swift
func importShelfSound(_ url: URL, epoch: UUID) async throws {
    try Task.checkCancellation()
    guard isProjectOpen, workspaceEpoch == epoch else { throw CancellationError() }
    guard operation == nil else { throw SoundShelf.Issue.busy }
    guard SoundShelfStorage.local(url) else { throw SoundShelf.Issue.unavailable }
    var outcome: Result<Void, Error> = .failure(CancellationError())
    await run("Importing media") { [self] in
        do {
            guard isProjectOpen, workspaceEpoch == epoch else { throw CancellationError() }
            try await append([url]) { source in
                let copy = try await MediaPipeline.importFile(source)
                guard copy.kind == .audio, isProjectOpen, workspaceEpoch == epoch else {
                    // append takes ownership only after this closure returns.
                    try? MediaPipeline.discardUncommittedImport(copy)
                    if copy.kind != .audio { throw SoundShelf.Issue.unsupported }
                    throw CancellationError()
                }
                return copy
            }
            outcome = .success(())
        } catch { outcome = .failure(error) }
    }
    try outcome.get()
}
```

On **Add to timeline**, capture the current insertion callback and item synchronously before starting asynchronous work. Stop audition playback, disable repeat submission and resolve the selected revision with `try await store.url(for: item)`. Pass only that freshly verified local URL to `try await captured.insert(url)`. **Dismiss the originating shelf only when insertion returns successfully**, after the independent project copy, preview preparation and save. Leave any unsaved mixer controls untouched. On failure keep the shelf open for retry. Ignore stale completions from a previous presentation.

## Acceptance checks

1. In draft A, place a 1,200-tick audio source at tick 300 with double speed on track 1. Insert the six-second diagnostic WAV once. Expect one selected clip at tick 900 lasting 3,600 ticks. Check matching source bytes in a fresh project-owned directory. Undo once restores A. Redo once restores the same asset ID. Remove the shelf entry, reopen A and verify playback.
2. Pause URL verification in A. Switch to draft B and resume the captured callback. Both drafts must remain unchanged, with no B history entry or modal dismissal. Repeat by closing A during the copy, allowing cancellation to drain before opening B.
3. Inject a failed project save. Check unchanged project and undo state, removal of only the uncommitted import, intact shelf bytes and a retryable sheet. A successful retry inserts exactly once.

## Ordered playlist insertion — next qualification

In an open project, choose a playlist and use **Add N displayed sounds to
timeline**. The captured order respects the playlist and the current search,
tag and favorite filters. A single explicit action imports up to 12 items and
512 MiB without truncating; larger selections must be filtered first.
All captured item revisions and file digests are checked under one local
library lease before copying. The existing sequence-scoped host appends
independent audio copies at the end of the audio lane in one project save
and one Undo. The imported project does not depend on the playlist or library
remaining available. A missing or changed member, a stale sequence or a
cancelled/failed import must not leave a partial edit.

Portable admission and ordered-history tests cover duplicate, stale and size
bounds and the one-Undo model. The new native `SOUND_PLAYLIST_TIMELINE_V1`
receipt requires two different real WAVs in reversed capture order, a deleted
member rejected before copy, exact independent file bytes, single Undo/Redo
and reopening after both shelf items are removed. Native qualification is
required before publication.
