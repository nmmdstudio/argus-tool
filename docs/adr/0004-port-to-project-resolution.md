# ADR-0004: Port-to-Project Resolution

- Status: Proposed — TODO: accept during M0
- Date: TODO
- References: `ROADMAP.md` §2 (ADR-004), `ARCHITECTURE.md` §3 (Ports & Processes), `TODO.md` M3

## Context

The port list must refresh within ~2s and label each listening socket with a human project name ("api-server", "argus-tool"), not a bare executable ("node"). The obvious approach — spawning `lsof` every second and walking working directories — burns CPU, is fragile under SIP, and produces process names instead of projects. Resolution must happen in-process: PID → socket → executable/CWD → project label.

## Decision (proposed)

- Enumerate listening TCP/UDP sockets natively via `libproc`: `proc_pidfdinfo` for socket descriptors, `proc_pidinfo` for process info. **No `lsof` subprocess at any cadence.**
- Resolve the CWD via `PROC_PIDVNODEPATHINFO`.
- Walk up from the CWD to the nearest project manifest and use the enclosing directory name as the label. Manifests to recognize: `.git/`, `package.json`, `Cargo.toml`, `Package.swift`, `pyproject.toml`.
- Cache PID → label with a TTL; evict on process exit.

## Consequences

**Positive:** no subprocess churn; < 2s refresh at low CPU; works without elevation for the current user's processes.

**Negative / risks:** `libproc` is sparsely documented — TODO: verify behavior for other users' processes and treat `EPERM` rows as "unfamiliar" rather than failing the scan.

## Open TODOs before acceptance

- [ ] Lock the manifest precedence when multiple match at once (recommendation: nearest ancestor wins).
- [ ] Define the fallback label when no manifest is found (executable basename).
- [ ] Set the cache TTL + maximum directory-walk depth as perf guardrails.
- [ ] Mirror the same algorithm on Windows (`GetExtendedTcpTable` / `GetExtendedUdpTable` + process CWD) in M5 with identical label rules for export parity.
