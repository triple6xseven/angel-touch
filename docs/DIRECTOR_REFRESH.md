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

Decoded-alpha verification: a count alone cannot identify shifted foreground
or pixels leaking into a transparent sticker margin. A result receipt refuses
an impossible singleton spanning multiple source pixels and occupied counts
beyond the sticker's permitted inner rectangle. `BatchCutoutAlphaWitness`
accepts contiguous packed upright RGBA8 row bands of at most 64 rows, retains
constant-size coordinates/counts, refuses incomplete/duplicate inputs and
checks cancellation before and after each band. Transparent output must match
the exact claimed foreground rectangle; sticker output must contain the
padded source bounds and preserve its entire clear margin. It is not a full
pixel-content comparison or evidence of Vision segmentation accuracy.

The review-only `Qualification/BatchCutout/decoded-alpha-review.patch` applies
to the historical #54/#51 verifier blob `f0b1a84fb179002c82593644abd34366ac21a693`
and replaces its existing independently decoded strip count with the bounded
witness in the same traversal. The resulting shared-host proposal is blob
`4d3ff7be24a24ec0456527b3c00a23e6095ad54e`, patch SHA-256
`d22c6031f8533b4c5d447818f0a62a54f485772e9a818ae342ae5d3d285d7fdb`.
No host file is changed on this branch. Before acceptance, the integrator
must prove CGImage strip top-left order using an asymmetric PNG with a
nonzero point above and below the 64-row seam, a same-count shifted PNG with
its own correct digest, and a sticker with same-count margin intrusion.
Keep both original large and small native cases and cancellation; no new
Mac run or device performance claim. The structural bounds do not validate
actual decoded positions until the host adapter is mounted and qualified.

Provider staging now binds the dedicated scratch root and newly created lease
directory to their directory device/inode identities. A moved/replaced
directory cannot publish a lease pointing at the replacement, and failed
copy or lease release will not retire a different directory at the old name.
The regression fixtures replace a child during the existing after-open hook
and replace the root after a successful copy; both retain the foreign bytes,
the moved owned bytes and the original source. Normal lease release still
cleans its own copy. This does not claim atomic protection against concurrent
filesystem mutation or certify a URL acquired before later replacement:
the host must keep its private staging root under exclusive ownership.

The export/share lease uses the same ordinary sequential directory-identity
principle on its separate scratch root and child. If either is replaced while
copying or verifying, the all-or-nothing share operation refuses publication;
cleanup and lease release do not erase the replacement. Tests use two real
authored PNG fixtures and the existing injected verifier to replace a share
directory just after final verification, and the root after publication. Both
check source, committed output, relocated share data and foreign bytes, plus
unchanged journal and the existing valid lease control. This is not a native
share-sheet or concurrent filesystem adversary claim; the host retains
exclusive scratch ownership and must not present stale URLs.
