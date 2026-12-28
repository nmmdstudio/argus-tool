# Argus Linux — Phase 3 prototype

Pure-native Linux desktop app for **Arch Linux** and **Debian/Ubuntu**
([ADR-0006](../docs/adr/0006-linux-stack.md)): Python 3.9+ stdlib core, GTK4 +
libadwaita UI, and every `shared/` contract implemented against the same
SQLite schema, export format, sync protocol, and analytics ping as the macOS
and Windows builds.

```
argus_linux/
├── models.py        # sync-v1 + export-v1 dataclasses (JSON = Swift ArgusShared schema)
├── collectors.py    # /proc + /sys parsers (injectable roots → testable anywhere)
├── ports.py         # listening sockets, port→project, safe termination (ADR-0004)
├── packages.py      # pacman / apt outdated-package checks
├── storage.py       # shared/schema/v1.sql on stdlib sqlite3 (WAL, rollups, pruning)
├── export.py        # export-v1 CSV columns + JSON envelope + filenames
├── sync_server.py   # sync-v1 host: TLS + RFC 6455 WebSocket + bearer auth
├── analytics.py     # analytics-ping-v1 heartbeat (24h throttle, opt-out)
├── cli.py           # argus-probe: live report / --watch / --serve
└── ui/app.py        # GTK4 + libadwaita dashboard (optional [gui] extra)
```

## Contract parity

| Shared contract | Linux module | Notes |
| --- | --- | --- |
| `shared/schema/v1.sql` | `storage.py` | Same DDL, WAL pragmas, `availability_mask` bits, 1m/15m rollups, 24h/30d pruning |
| `shared/specs/export-v1.md` | `export.py` | Identical `CSV_COLUMNS`, envelope JSON keys, colon-free filenames |
| `shared/specs/sync-protocol-v1.md` | `models.py`, `sync_server.py` | Frame/pairing JSON byte-matches the Swift schema; `wss://<host>:48291/argus/v1` |
| `shared/specs/analytics-ping-v1.md` | `analytics.py` | `{install_id, platform}` only, 24h throttle, never raises |

## Requirements

- **Core/CLI/server/tests:** Python 3.9+ — nothing else (zero pip dependencies).
- **GUI (optional):** GTK 4 + libadwaita + PyGObject.

## Install

```bash
# From source (any POSIX host, incl. macOS for development)
python3 -m pip install -e linux           # core only
python3 -m pip install -e 'linux[gui]'    # + PyGObject (needs system GTK4)

# Arch Linux
cd linux/packaging/arch && makepkg -si

# Debian / Ubuntu
cd linux/packaging/debian && ./build-deb.sh && sudo apt install ../argus_0.1.0_all.deb
```

## Run

```bash
argus-probe                    # one live report: snapshot + LAN/Tailscale IPs + ports
argus-probe --watch -i 1       # live, 1s cadence
argus-probe --serve            # Host Mode: TLS sync-v1 server + pairing payload
python3 -m argus_linux.ui      # GTK4/libadwaita dashboard (Overview … Settings)
systemctl --user enable --now argus.service   # headless Host Mode after .deb/PKGBUILD install
```

## Tests

Runs anywhere POSIX (fixture `/proc` + `/sys` trees — no Linux required):

```bash
PYTHONPATH=linux python3 -m unittest discover -s linux/tests -v
```

## Development notes

- Every collector/parser takes `proc_root`/`sys_root` (ADR-0006) — write
  fixture trees in `tempfile` dirs and assert; that is exactly what
  `linux/tests/` does.
- JSON compatibility with the Swift apps is contract-tested in
  `test_sync_and_analytics.py`; change `models.py` and the Swift schema
  together or not at all.
- The GUI is intentionally thin: all real logic lives in UI-free modules.
