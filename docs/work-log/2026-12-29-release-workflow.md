# Release workflow

- `.github/workflows/release.yaml` packages the chart, pushes it to
  `oci://ghcr.io/toamto94/charts/hostel` and creates a tag with a GitHub release. The
  `charts/` part of the address leaves `ghcr.io/toamto94/hostel` free for an image.
- It is started by hand only. A tag or a version change as trigger was rejected,
  because publishing must stay a separate decision and cannot be fully undone.
- It stops unless it runs on `main`, the entered version equals `Chart.yaml`, the
  version is new, and `tests` and `e2e` have passed for exactly this commit.
- The installation docs use the published address.
- GitHub's docs disagree on whether a package first created by a workflow is private
  or takes the visibility of the repository. In practice it was public at once.
- Not included: signing or provenance of the chart, a listing on Artifact Hub.
- Validated: `actionlint`; the check step against the real runs on `main` (passes for the
  current commit; refuses another branch, a wrong version, a commit without passed
  tests, and with a stubbed answer an existing tag); package, push, refused second
  push and pull with a local registry; the pulled chart renders the same manifests.
- Released 0.1.0 from `aa257e3` with Tom's approval: both jobs passed, tag and GitHub
  release exist, and ghcr.io serves the chart's manifest without a login. Not tested: a
  complete download and install from ghcr.io (its download host was blocked here).
