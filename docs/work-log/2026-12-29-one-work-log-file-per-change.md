# One work log file per change

- Every pull request added its entry at the end of one document and changed the status
  at its top, so parallel pull requests nearly always conflicted there.
- Now each change adds its own file to `docs/work-log`, and there is no index to update.
  The design sections moved to `docs/design.md`, which changes only with the design. The
  old path keeps a pointer, because the README of chart 0.1.0 links to it.
- Rejected: `merge=union` in `.gitattributes`. GitHub does not promise to use it for
  pull requests, and it does not help with the status at the top.
- Validated: apart from the status section and references to other sections, every line of
  the old document is in the new files.
