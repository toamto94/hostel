# Name the second cause of the memory alert

- `HostelCollectorShortOfMemory` looks at `otelcol_receiver_refused_*`. A push counts there, too,
  if its sender gives up or disappears before the answer (reproduced earlier, see
  [the work log of the unknown senders](2026-12-30-drop-pushed-data-of-unknown-senders.md)).
- The alert, the alert table and the troubleshooting tables now name both causes, and the log
  message that tells them apart.
- The condition and the name of the alert stay the same, so existing silences and routes keep
  working. The counter does not tell the two causes apart.
- Documentation only: the chart is unchanged.
