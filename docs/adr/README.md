# Architecture Decision Records (ADR)

ADRs record **why** a choice was made, not just what was chosen. Per `ROADMAP.md` §2, these five are resolved during **M0** — before writing UI code — because each one prevents a costly rewrite later.

## Lifecycle

`Proposed → Accepted → Superseded` (by a new ADR). Never edit an accepted ADR's Decision; supersede it instead.

## Template

```markdown
# ADR-NNNN: Title

- Status: Proposed
- Date: YYYY-MM-DD
- References: ROADMAP.md / ARCHITECTURE.md sections

## Context
The forces at play and the problem being solved.

## Decision
What we will do, stated in the present tense.

## Consequences
What becomes easier, what becomes harder, what risk we knowingly accepted.
```

## Index

| ADR | Title | Status |
| --- | --- | --- |
| [0001](./0001-macos-process-topology.md) | macOS Process Topology | Proposed |
| [0002](./0002-apple-silicon-sensor-privileges.md) | Apple Silicon Sensors vs Privileged Helper | Proposed |
| [0003](./0003-sqlite-concurrency-and-rollups.md) | SQLite Concurrency & Downsampling | Proposed |
| [0004](./0004-port-to-project-resolution.md) | Port-to-Project Resolution | Proposed |
| [0005](./0005-windows-stack.md) | Windows Stack | Accepted |
| [0006](./0006-linux-stack.md) | Linux Stack | Accepted |
| [0007](./0007-workstation-modules-and-sync-extension.md) | Workstation Modules & Sync Extension | Accepted |

## TODO

- [ ] Walk each ADR from `Proposed` to `Accepted` during M0.
- [ ] Record the ADR-0002 hardware spike results (M1) back into that ADR.
- [ ] Revisit ADR-0005 right before M5 kickoff (toolchain versions).
