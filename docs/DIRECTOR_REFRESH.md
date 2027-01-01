# Director / Batch Cutout portable reconciliation

This review-only branch retains the prior Director evidence checkpoint as a parent,
but starts its working tree from merged main 08edfba. Only dedicated Director and
Batch Cutout pure-core modules and tests are carried; the old integration PR #54
and native files remain available at their historical refs. No shared editor,
document codec, renderer, or common CI files are replaced.

* A picture montage must include its exact subject-matte companion record.
  Missing/wrong-duration/wrong-kind sources are refused, not dropped. Evidence
  and speech scope remain available. The soundtrack review obtains the record
  from its validated base catalog and append rechecks the full montage catalog.
  The host must provide the selected companion in the baseline builder and
  revalidate the corresponding native file key after asynchronous preparation.
* Baseline append can dry-run the entire reviewed ProjectDocument. This catches
  clip-ID collisions in inactive sequences and preserves shared assets, all
  other sequences, and document-level history. The caller still owns the
  workspace/operation generation and actual file identity checks.
* Transparent cutout receipts cannot claim more occupied pixels than their
  foreground bounding rectangle. Sticker outlines may legitimately expand
  occupied support. This is a conservative structural check, not a decoded
  pixel verification or claim that production PNGs were corrupt.

Regression tests replay the previous asset-only montage and active-only append,
exercise current catalog/sequence validation and reopen/undo, and reject
impossible cutout geometry on commit and recovery without changing the attempt.
Native mounts, file-identity revalidation and the v14 dynamic-caption codec
remain separate integrator tasks. No Mac job is triggered by this branch.

Additional guards: direct baseline and rhythm builders reject cuts through newly edited caption groups; the rhythm builder rejects overflowing absolute append endpoints. Cutout recovery and discard recognize only exact generated item directory names (not permissive UUID spellings or omitted separators); interrupted receipt writes remain in a known private pending path. No filesystem power-loss or native decoding claim.

Rhythm refinement now binds each generated, manually reviewed or replaced draft
to the exact immutable, canonical DirectorEvidence used to score it. A same-scope
rescan with missing or degraded observations cannot reuse obsolete reasons or
scores; it must rebuild the baseline explicitly. Equivalent re-admission of
the same observations is accepted. Value-semantic arrays can share their storage
with the existing bounded scan; this is not a new scan, persisted cache, byte
identity check or device memory benchmark. Native file/host revision checks
remain mandatory. The isolated test compares all three draft paths on missing
and degraded quality against the pinned previous planner.
