## Unreleased

- New: `runtime_dashboard`, a router macro that mounts the Runtime Dashboard,
  with a sidebar, a node picker, and the Overview page. The host's router must
  enforce who may open it.
- New: `Phantom.Dashboard.History`, a bounded history of MCP calls on each node.
  `Phantom.Dashboard.History.ETSStore`, the default, keeps the latest 1,000
  entries in memory, and `Phantom.Dashboard.History.DETSStore` also keeps them
  in a file across restarts. Nothing records calls to it yet.
