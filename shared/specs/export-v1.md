# Spec: Export Format v1 (`export-v1`)

> **Status:** v1 LOCKED (raw tier) — §1/§3/§4/§5 are normative and enforced by
> golden fixtures in [`shared/specs/fixtures/`](./fixtures/).
> **Canonical references:** `ARCHITECTURE.md` §5 (Storage/Export), `shared/schema/v1.sql`.
> **Implementations:** macOS `ArgusCore` (Swift) · Linux `argus_linux` (Python) · Windows `Argus.Core` (C#) — identical names, ordering, units, and time format so external analysis scripts work unchanged on files from every platform.

## 1. Cross-Platform Guarantees (LOCKED)

The golden fixtures are the byte-level contract; CI fails when any platform's
exporter drifts from them:

- [`fixtures/export-v1-raw.csv`](./fixtures/export-v1-raw.csv) — the canonical
  11-column CSV with two deterministic rows (one fully populated, one minimal).
- [`fixtures/export-v1-raw.json`](./fixtures/export-v1-raw.json) — the canonical
  `export-v1` envelope for the same two rows, with `generated_at` pinned to
  `2026-12-15T12:05:00Z`.
- Enforcers: `macos/Packages/ArgusCore/Tests/ArgusCoreTests/BenchmarkAndExportGoldenTests.swift`
  (byte-for-byte) and `linux/tests/test_export_golden.py` (byte-for-byte CSV;
  JSON compared after normalizing the two allowed-varying fields: `generated_at`
  and `host.platform`).

Sensor availability is serialized identically everywhere: a metric a host
cannot sample renders as an empty CSV cell / an omitted JSON key (§3) — never
`0`, never a fabricated value.

## 2. Resolution Tiers

Exactly one tier per export request:

| Tier | Source table | Bucket | Candidate windows |
| --- | --- | --- | --- |
| `raw` | `raw_samples` | 1–2s | last 1m / 15m / 1h |
| `1m` | `rollup_1m` | 1 min | last 24h / 7d / 30d |
| `15m` | `rollup_15m` | 15 min | last 30d / 90d / 1y |

- [ ] TODO: lock the allowed windows per tier (spec + export UI must agree).
- [ ] TODO: define behavior when a requested window extends beyond retention — clip and annotate in metadata rather than erroring.

## 3. Time Format & Units (LOCKED)

- Timestamps: **ISO-8601 UTC at seconds precision, `YYYY-MM-DDTHH:MM:SSZ`**
  (e.g. `2026-12-15T12:00:00Z`) — in both CSV and JSON. Epoch millis stay
  DB-internal (`v1.sql`) and never appear in exports.
- Units (matching `v1.sql` semantics):
  - utilization/percent: `0.0–100.0` (CPU, GPU, NPU, brightness)
  - memory: integer bytes (never MiB/GiB)
  - network: bytes/sec
  - temperatures: °C
- **NULL semantics (LOCKED):** a sensor that did not report renders as an
  EMPTY CSV cell; in `samples` objects the corresponding key is OMITTED
  entirely. Never `0`, never a fabricated reading, never an explicit `null`.

## 4. CSV Contract (LOCKED)

- RFC 4180: comma delimiter, header row always present, UTF-8, `\n` line
  endings, trailing newline. Every field is numeric or fixed vocabulary, so no
  quoting is emitted today (add an escaping rule before ever introducing a
  free-text field).
- **Canonical 11-column order** — identical in the Swift, Python, and C#
  exporters (`MetricsExporter.csvColumns` / `argus_linux.export.CSV_COLUMNS`):

  ```text
  timestamp,cpu_usage_percent,memory_used_bytes,memory_total_bytes,memory_pressure,
  gpu_usage_percent,npu_usage_percent,thermal_celsius,net_down_bytes_per_sec,
  net_up_bytes_per_sec,display_brightness
  ```

- Timestamps per §3; missing sensors per §3 (see the fixture's minimal row for
  the exact empty-cell layout, including the trailing comma for a missing
  `display_brightness`).
- **Filename (LOCKED):** `argus_<tier>_<YYYYMMDDTHHMMSSZ>_<YYYYMMDDTHHMMSSZ>.<ext>`
  — UTC, colon-free (safe for every filesystem), leading dot on the extension
  stripped (e.g. `argus_raw_20261215T120000Z_20261215T120001Z.csv`).
- Byte-level reference: [`fixtures/export-v1-raw.csv`](./fixtures/export-v1-raw.csv).
- [ ] TODO: rollup CSVs (1m/15m tiers) render one row per bucket from
      `*_min/_avg/_max` triplets — lock that column set when the rollup export
      UI lands (additive v1.x change; the raw column order above never changes).

## 5. JSON Contract (LOCKED)

```json
{
  "spec": "argus-export",
  "version": 1,
  "generated_at": "2026-12-15T12:05:00Z",
  "tier": "raw",
  "window": { "start": "2026-12-15T12:00:00Z", "end": "2026-12-15T12:00:01Z" },
  "host": { "platform": "macos", "argus_version": "0.1.0" },
  "samples": [
    {
      "brightness": { "level": 0.75 },
      "cpu": { "usagePercent": 42.5 },
      "gpu": { "usagePercent": 18.25 },
      "memory": { "pressure": "nominal", "totalBytes": 17179869184, "usedBytes": 8589934592 },
      "network": { "bytesPerSecondIn": 102400, "bytesPerSecondOut": 20480 },
      "npu": { "usagePercent": 5.5 },
      "thermal": { "celsius": 51.25, "sensor": "CPU" },
      "timestamp": "2026-12-15T12:00:00Z"
    }
  ]
}
```

- Envelope keys: `spec`, `version`, `generated_at`, `tier`, `window{start,end}`,
  `host{platform,argus_version}`, `samples`. Encoding is **compact JSON with
  sorted keys**, byte-identical across platforms.
- `samples` use the per-snapshot schema shown (camelCase metric keys); keys
  for unsampled optional metrics are OMITTED (§3). Dates are ISO-8601 UTC (§3).
- `host` carries platform string + app version ONLY — no hardware model, per
  the minimal-analytics stance in `ARCHITECTURE.md` §8.
- `generated_at` is caller-suppliable for deterministic exports (defaults to
  "now"); the golden fixture pins `2026-12-15T12:05:00Z`. `host.platform` is
  the only other allowed-varying field between platforms.
- Byte-level reference: [`fixtures/export-v1-raw.json`](./fixtures/export-v1-raw.json).
- [ ] TODO: define streaming/chunking behavior for very large raw windows.

## 6. Versioning & Compatibility

- `"version": 1` never changes shape; additive or breaking changes ship as `export-v2.md` + `v2.sql` in lockstep.
- [ ] TODO: define the v1 deprecation policy once v2 exists.

## 7. Open Questions

- [ ] TODO: if per-display or per-GPU detail tables are added to `v1.sql` later, do exports include them (and at which tier)?
