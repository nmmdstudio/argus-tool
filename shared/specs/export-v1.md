# Spec: Export Format v1 (`export-v1`)

> **Status:** Draft — resolve all TODOs before M1 exit (ArgusCore exporters).
> **Canonical references:** `ARCHITECTURE.md` §5 (Storage/Export), `shared/schema/v1.sql`.
> **Implementations:** macOS `ArgusCore` (M1) · Windows `Argus.Core` (M5) — identical names, ordering, units, and time format on both platforms so external analysis scripts work unchanged.

## 1. Cross-Platform Guarantees

- [ ] TODO: add a golden-file test (checked-in fixtures under `shared/specs/fixtures/`) that fails CI when either platform's CSV/JSON drifts from this spec.
- [ ] TODO: state the policy for unrepresented columns (sensor unavailable on one platform) — same NULL/empty rules on both.

## 2. Resolution Tiers

Exactly one tier per export request:

| Tier | Source table | Bucket | Candidate windows |
| --- | --- | --- | --- |
| `raw` | `raw_samples` | 1–2s | last 1m / 15m / 1h |
| `1m` | `rollup_1m` | 1 min | last 24h / 7d / 30d |
| `15m` | `rollup_15m` | 15 min | last 30d / 90d / 1y |

- [ ] TODO: lock the allowed windows per tier (spec + export UI must agree).
- [ ] TODO: define behavior when a requested window extends beyond retention — clip and annotate in metadata rather than erroring.

## 3. Time Format & Units

- [ ] TODO: pick ONE timestamp format for exports — recommendation: ISO 8601 UTC (`2026-12-15T12:34:56.789Z`) for human-friendliness; epoch millis stays DB-only.
- Units (must match `v1.sql` column semantics):
  - utilization/percent: `0.0–100.0` (CPU, GPU, NPU, brightness, memory pressure)
  - memory: integer bytes (never MiB/GiB)
  - network: bytes/sec
  - temperatures: °C
- [ ] TODO: define NULL semantics in output — empty CSV cell / omitted JSON key, never `0`.

## 4. CSV Contract

- RFC 4180: comma delimiter, header row always present, UTF-8, `\n` line endings.
- Filename: `argus_<tier>_<start>_<end>.csv`
  - [ ] TODO: finalize the embedded timestamp format (sortable, no colons).
- Canonical column order (draft — names must match `v1.sql` exactly):

  ```text
  ts_millis,cpu_total_pct,cpu_user_pct,cpu_system_pct,load_avg_1m,
  mem_total_bytes,mem_used_bytes,mem_available_bytes,swap_used_bytes,mem_pressure_pct,
  gpu_util_pct,npu_util_pct,npu_power_mw,cpu_temp_c,gpu_temp_c,thermal_state,
  brightness_pct,net_rx_bytes_sec,net_tx_bytes_sec,availability_mask
  ```

- [ ] TODO: review/trim this list — do we export `availability_mask` at all?
- [ ] TODO: define rollup CSV columns (`*_min/_avg/_max` triplets per `v1.sql`).

## 5. JSON Contract

```json
{
  "spec": "argus-export",
  "version": 1,
  "generated_at": "<TODO ISO-8601>",
  "tier": "raw | 1m | 15m",
  "window": { "start": "<TODO>", "end": "<TODO>" },
  "host": { "platform": "macos | windows", "argus_version": "<TODO>" },
  "samples": [
    { "ts_millis": 0, "cpu_total_pct": 12.5, "TODO": "remaining fields mirror the CSV column set" }
  ]
}
```

- [ ] TODO: finalize the `host` block — platform + app version only? (Keep consistent with the minimal-analytics stance in `ARCHITECTURE.md` §8: no hardware model.)
- [ ] TODO: define streaming/chunking behavior for large raw windows.

## 6. Versioning & Compatibility

- `"version": 1` never changes shape; additive or breaking changes ship as `export-v2.md` + `v2.sql` in lockstep.
- [ ] TODO: define the v1 deprecation policy once v2 exists.

## 7. Open Questions

- [ ] TODO: if per-display or per-GPU detail tables are added to `v1.sql` later, do exports include them (and at which tier)?
