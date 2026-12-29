# Accept `denyFSAccessThroughSMs` in the values schema

- The schema rejected `targetAllocator.prometheusCR.denyFSAccessThroughSMs`, so
  only `platformMonitors` could set it. It is now a boolean in the schema, for
  users who configure the target allocator themselves.
- The chart sets no default for them: it is off, as in the operator, unless they set
  it. With `platformMonitors` it stays on, even if the values say `false`.
- Validated: render tests and the routing tests with the real 0.167.0 Collector.
  Not run in a cluster.
