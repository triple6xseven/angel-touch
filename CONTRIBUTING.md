# Contributing to Angel Touch

## Branches and reviews

Name a branch for the work it contains, not the person, editor, automation tool,
or machine used to make it.

- `feature/<short-description>` — new functionality.
- `fix/<short-description>` — a reproduced defect.
- `refactor/<short-description>` — an internal improvement.
- `docs/<short-description>`, `test/<short-description>` — documentation and tests.

Examples: `feature/privacy-region-tracking`, `fix/export-timing`,
`refactor/timeline-index`, and `docs/device-compatibility`.

Start from the latest appropriate base, use a unique descriptive branch name,
and keep each branch focused on one reviewable objective. Coordinate file
ownership and dependencies before editing a shared path. Existing open reviews
retain their original head branch until the review and required checks finish;
renaming or deleting an open head can close the pull request. After a successful
merge, remove obsolete branches only when no active reviews, dependencies or
release references still need them. Preserve commits, contributor attribution,
licenses and reproducible evidence.

## Qualification

Run the applicable tests and keep observed outcomes distinct from proposed
behavior. Integrate changes into protected main only through a pull request
with successful `editing-core` and `ios-native` checks for the exact revision.
Do not bypass protection, rewrite history, force-push shared work, or discard
another contributor's changes. Keep signing credentials, private media and
personal device details out of Git.
