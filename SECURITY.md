# Security

Angel Touch is an open-source, local-first iOS editor. Public source code is
readable and forkable; write access is limited to authorized maintainers.

## Reporting security issues

Please use the repository's private vulnerability reporting feature if available.
Do not post credentials, unreleased media, crash logs containing personal
information, or exploitable details in public issues. If private reporting is
unavailable, request a private contact channel without including the details.

## Release and development controls

- Pull requests execute the read-only editing-core and native iOS qualification.
  Release publication receives write access only on a push to main after both
  checks succeed. The public IPA is unsigned; verify its published SHA-256
  before signing it locally. Never share Apple signing credentials.
- Third-party GitHub Actions are pinned to full commit SHAs from their official
  repositories. Dependency updates are reviewable pull requests, not automatic
  production changes. Do not retain checkout credentials after checkout.
- Keep secrets out of the repository, workflow logs, fixtures and public
  artifacts. Use only synthetic media in CI.
- Recommended repository settings: an active default-branch ruleset requiring
  pull requests and the editing-core/ios-native checks; block force-push and
  deletion on the default branch. Require external approvals only when an
  independent reviewer is available; preserve the verified solo-maintainer
  release workflow. Enable secret scanning and push protection where available.
  Enable release immutability for future releases where available; publish
  IPA/source/checksum as a draft before publishing, and issue a new build
  rather than replacing published assets. Administrative settings are
  separate from this source file.
