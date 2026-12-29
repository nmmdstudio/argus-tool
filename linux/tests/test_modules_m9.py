"""Milestone 9 module tests (ADR-0007): the v2 SQLite store — v1 -> v2
upgrade, idempotent re-open, ``module_samples``/``events`` round-trips — and
the pure-stdlib ``localai``/``usage`` parsers over injected fixtures
(ADR-0006: everything runs offline on any POSIX host).
"""

import json
import sqlite3
import tempfile
import unittest
import uuid
from datetime import datetime, timezone
from pathlib import Path

from argus_linux.modules import (
    DEFAULT_PRICING,
    InstalledModel,
    ModelPricing,
    ModuleMetricValue,
    ModuleSnapshot,
    ResidentModel,
    WorkstationEvent,
    classify_bottleneck,
    parse_claude_code_jsonl,
    parse_codex_jsonl,
    parse_llamacpp_metrics,
    parse_llamacpp_slots,
    parse_ollama_ps,
    parse_ollama_tags,
    parse_openai_models,
    resolve_pricing,
    speed_test_math,
    summarize_usage,
)
from argus_linux.modules.usage import UsageRecord
from argus_linux.storage import MetricsStore

T0 = datetime(2026, 12, 29, 12, 0, 0, tzinfo=timezone.utc)
T0_MS = int(T0.timestamp() * 1000)

# The raw_samples shape an older (v1-only) build would have left behind —
# the full shared/schema/v1.sql table.
V1_ONLY_DDL = """
CREATE TABLE schema_migrations (
    version           INTEGER PRIMARY KEY,
    name              TEXT    NOT NULL,
    applied_at_millis INTEGER NOT NULL
);
CREATE TABLE raw_samples (
    id                  INTEGER PRIMARY KEY,
    ts_millis           INTEGER NOT NULL,
    cpu_total_pct       REAL,
    cpu_user_pct        REAL,
    cpu_system_pct      REAL,
    load_avg_1m         REAL,
    mem_total_bytes     INTEGER NOT NULL,
    mem_used_bytes      INTEGER,
    mem_available_bytes INTEGER,
    swap_used_bytes     INTEGER,
    mem_pressure_pct    REAL,
    gpu_util_pct        REAL,
    npu_util_pct        REAL,
    npu_power_mw        INTEGER,
    cpu_temp_c          REAL,
    gpu_temp_c          REAL,
    thermal_state       TEXT,
    brightness_pct      REAL,
    net_rx_bytes_sec    REAL,
    net_tx_bytes_sec    REAL,
    availability_mask   INTEGER NOT NULL DEFAULT 0
);
INSERT INTO schema_migrations (version, name, applied_at_millis)
    VALUES (1, 'v1-baseline', 0);
INSERT INTO raw_samples (ts_millis, cpu_total_pct, mem_total_bytes, mem_used_bytes)
    VALUES (3600000, 42.5, 17179869184, 8589934592);
"""


class StorageV2Tests(unittest.TestCase):
    """v2 migration on open + module_samples/events round-trips (v2.sql)."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "metrics.sqlite"

    def _open_store(self) -> MetricsStore:
        store = MetricsStore(self.path)
        self.addCleanup(store.close)
        return store

    def _versions(self, store: MetricsStore):
        return [
            row[0]
            for row in store._conn.execute(
                "SELECT version FROM schema_migrations ORDER BY version"
            )
        ]

    def test_fresh_database_seeds_both_migrations(self) -> None:
        store = self._open_store()
        self.assertEqual(self._versions(store), [1, 2])
        self.assertEqual(store._table_count("module_samples"), 0)
        self.assertEqual(store._table_count("events"), 0)
        indexes = {
            row[0]
            for row in store._conn.execute(
                "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'idx_%'"
            )
        }
        self.assertIn("idx_module_samples_mod_ts", indexes)
        self.assertIn("idx_events_ts", indexes)

    def test_v1_only_database_upgrades_cleanly_without_losing_raw_samples(self) -> None:
        conn = sqlite3.connect(self.path)
        try:
            conn.executescript(V1_ONLY_DDL)
            conn.commit()
        finally:
            conn.close()

        store = self._open_store()
        self.assertEqual(self._versions(store), [1, 2])
        self.assertEqual(store._table_count("raw_samples"), 1)
        snapshots = store.query_raw_snapshots(0, 3_600_000)
        self.assertEqual(len(snapshots), 1)
        self.assertEqual(snapshots[0].memory.total_bytes, 17_179_869_184)
        self.assertEqual(snapshots[0].cpu.usage_percent, 42.5)

    def test_reopen_is_idempotent_for_the_v2_migration_row(self) -> None:
        self._open_store()
        self._open_store()
        self._open_store()
        store = self._open_store()
        self.assertEqual(
            store._conn.execute(
                "SELECT COUNT(*) FROM schema_migrations WHERE version = 2"
            ).fetchone()[0],
            1,
        )
        self.assertEqual(
            store._conn.execute("SELECT COUNT(*) FROM schema_migrations").fetchone()[0],
            2,
        )

    def test_module_snapshot_round_trips_every_value_kind(self) -> None:
        store = self._open_store()
        snapshot = ModuleSnapshot(
            module_id="localai",
            timestamp=T0,
            status="ok",
            summary="Ollama · qwen3:14b · 81.4 tok/s",
            metrics={
                "decodeTokPerSec": ModuleMetricValue.of_number(81.4),
                "engineRunning": ModuleMetricValue.of_bool(True),
                "bottleneck": ModuleMetricValue.of_text("VRAM spill"),
            },
        )
        store.record_module_snapshot(snapshot)

        rows = store.query_module_samples("localai", T0_MS - 60_000, T0_MS + 60_000)
        self.assertEqual(
            [row.key for row in rows],
            ["bottleneck", "decodeTokPerSec", "engineRunning"],  # sorted keys
        )
        self.assertEqual(
            [row.value for row in rows],
            [
                ModuleMetricValue.of_text("VRAM spill"),
                ModuleMetricValue.of_number(81.4),
                ModuleMetricValue.of_bool(True),
            ],
        )
        self.assertTrue(all(row.timestamp_ms == T0_MS for row in rows))

    def test_query_module_samples_filters_by_module_and_window(self) -> None:
        store = self._open_store()
        store.record_module_snapshot(
            ModuleSnapshot(
                module_id="localai",
                timestamp=T0,
                status="ok",
                summary="",
                metrics={"decodeTokPerSec": ModuleMetricValue.of_number(81.4)},
            )
        )
        store.record_module_snapshot(
            ModuleSnapshot(
                module_id="usage",
                timestamp=T0,
                status="ok",
                summary="",
                metrics={"totalTokens": ModuleMetricValue.of_number(1_000)},
            )
        )
        self.assertEqual(
            store.query_module_samples("usage", T0_MS - 1_000, T0_MS + 1_000),
            [
                store.query_module_samples("usage", T0_MS - 1_000, T0_MS + 1_000)[0]
            ],
        )
        # Wrong module -> empty; empty window -> empty (NULL never means 0).
        self.assertEqual(store.query_module_samples("vms", T0_MS, T0_MS), [])
        self.assertEqual(store.query_module_samples("localai", T0_MS + 1, T0_MS + 2), [])

    def test_empty_metrics_snapshot_writes_no_rows(self) -> None:
        store = self._open_store()
        store.record_module_snapshot(
            ModuleSnapshot(module_id="localai", timestamp=T0, status="ok", summary="", metrics={})
        )
        self.assertEqual(
            store.query_module_samples("localai", T0_MS - 60_000, T0_MS + 60_000), []
        )
        self.assertEqual(store._table_count("module_samples"), 0)

    def test_record_event_and_query_events_reverse_chronological_and_limit(self) -> None:
        store = self._open_store()
        for index, offset in enumerate((0, 10, 20)):
            store.record_event(
                WorkstationEvent(
                    id=uuid.uuid4(),
                    timestamp=datetime.fromtimestamp(T0.timestamp() + offset, tz=timezone.utc),
                    module_id="workstation",
                    kind=f"event-{index}",
                    text=f"iOS dist cert expires in {9 - index} days.",
                )
            )

        events = store.query_events()
        self.assertEqual([event.kind for event in events], ["event-2", "event-1", "event-0"])
        self.assertEqual(
            [event.timestamp for event in events],
            [
                datetime.fromtimestamp(T0.timestamp() + 20, tz=timezone.utc),
                datetime.fromtimestamp(T0.timestamp() + 10, tz=timezone.utc),
                T0,
            ],
        )
        self.assertEqual(
            [event.kind for event in store.query_events(limit=2)], ["event-2", "event-1"]
        )
        # Identity is re-derived from the rowid, so repeated queries agree.
        self.assertEqual(store.query_events(), events)


class LocalAIModuleTests(unittest.TestCase):
    """localai parsers + speed test math over injected payloads."""

    def test_parse_ollama_ps(self) -> None:
        payload = {
            "models": [
                {
                    "name": "qwen3:14b",
                    "size": 8_100_000_000,
                    "size_vram": 7_200_000_000,
                    "expires_at": "2026-12-29T12:05:00Z",
                },
                {"model": "llama3.2:3b", "size": 2_000_000_000, "size_vram": 2_000_000_000},
            ]
        }
        models = parse_ollama_ps(payload)
        self.assertEqual([m.name for m in models], ["qwen3:14b", "llama3.2:3b"])
        self.assertEqual(models[0].size_bytes, 8_100_000_000)
        self.assertEqual(models[0].vram_bytes, 7_200_000_000)
        self.assertEqual(models[0].expires_at, "2026-12-29T12:05:00Z")
        self.assertIsNone(models[1].expires_at)
        # Malformed input never raises.
        self.assertEqual(parse_ollama_ps({}), [])
        self.assertEqual(
            parse_ollama_ps({"models": ["junk", {"name": "x"}]}), [ResidentModel(name="x")]
        )

    def test_parse_ollama_tags(self) -> None:
        payload = {
            "models": [
                {
                    "name": "qwen3:14b",
                    "details": {"parameter_size": "14.8B", "quantization_level": "Q4_K_M"},
                }
            ]
        }
        self.assertEqual(
            parse_ollama_tags(payload),
            [InstalledModel(name="qwen3:14b", parameters="14.8B", quantization="Q4_K_M")],
        )
        self.assertEqual(parse_ollama_tags({}), [])

    def test_speed_test_math(self) -> None:
        payload = {
            "load_duration": 150_000_000,
            "prompt_eval_count": 100,
            "prompt_eval_duration": 250_000_000,
            "eval_count": 250,
            "eval_duration": 2_500_000_000,
            "total_duration": 2_900_000_000,
        }
        result = speed_test_math(payload)
        self.assertAlmostEqual(result.decode_tok_per_sec, 100.0)
        self.assertAlmostEqual(result.prefill_tok_per_sec, 400.0)
        self.assertAlmostEqual(result.ttft_ms, 400.0)
        # Missing fields (fully cached prompt) never divide by zero.
        empty = speed_test_math({})
        self.assertEqual(
            (empty.decode_tok_per_sec, empty.prefill_tok_per_sec, empty.ttft_ms),
            (0.0, 0.0, 0.0),
        )

    def test_parse_llamacpp_metrics(self) -> None:
        text = "\n".join(
            [
                "# HELP llamacpp:tokens_predicted Total number of tokens predicted.",
                "# TYPE llamacpp:tokens_predicted counter",
                "llamacpp:tokens_predicted 12345",
                'llamacpp:prompt_tokens_seconds{quant="Q4_K_M"} 0.03125 1700000000000',
                "llamacpp:slots_processing 2",
                "bogus_line_without_value",
                "llamacpp:not_a_number xyz",
                "llamacpp:tokens_predicted 12346",
                "",
            ]
        )
        metrics = parse_llamacpp_metrics(text)
        self.assertEqual(metrics["llamacpp:tokens_predicted"], 12346.0)  # last sample wins
        self.assertEqual(metrics['llamacpp:prompt_tokens_seconds{quant="Q4_K_M"}'], 0.03125)
        self.assertEqual(metrics["llamacpp:slots_processing"], 2.0)
        self.assertNotIn("bogus_line_without_value", metrics)
        self.assertNotIn("llamacpp:not_a_number", metrics)

    def test_parse_llamacpp_slots(self) -> None:
        payload = {
            "slots": [
                {"id": 0, "model": "qwen3:14b", "n_ctx": 4096, "n_tokens": 123, "is_processing": True}
            ]
        }
        self.assertEqual(
            parse_llamacpp_slots(payload),
            [ResidentModel(name="qwen3:14b", context_used=123, context_total=4096)],
        )
        # Bare-array form and junk never raise.
        self.assertEqual(parse_llamacpp_slots([{"id": 1}]), [ResidentModel(name="slot-1")])
        self.assertEqual(parse_llamacpp_slots("nope"), [])

    def test_parse_openai_models(self) -> None:
        payload = {"data": [{"id": "qwen/qwen3-14b"}, {"id": ""}, {"other": 1}]}
        self.assertEqual(parse_openai_models(payload), ["qwen/qwen3-14b"])
        self.assertEqual(parse_openai_models({}), [])

    def test_classify_bottleneck(self) -> None:
        healthy = ResidentModel(name="qwen3:14b", size_bytes=8, vram_bytes=8)
        spill = ResidentModel(name="qwen3:14b", size_bytes=8, vram_bytes=6)
        offload = ResidentModel(name="qwen3:14b", size_bytes=8, vram_bytes=0)

        self.assertEqual(classify_bottleneck([]), "")
        self.assertEqual(classify_bottleneck([healthy]), "")
        self.assertEqual(classify_bottleneck([healthy], thermal_c=85.0), "thermal")
        self.assertEqual(classify_bottleneck([healthy], memory_pressure=90.0), "paging")
        self.assertEqual(
            classify_bottleneck([spill], thermal_c=84.0, memory_pressure=89.0),
            "VRAM spill",
        )
        self.assertEqual(classify_bottleneck([offload]), "CPU offload")
        # Precedence, loudest first: thermal > paging > spill > offload.
        self.assertEqual(classify_bottleneck([offload], thermal_c=90.0), "thermal")
        self.assertEqual(classify_bottleneck([offload], memory_pressure=95.0), "paging")


class UsageModuleTests(unittest.TestCase):
    """usage pricing resolver, JSONL dedupe, and summarize_usage."""

    def test_resolve_pricing_uses_longest_prefix(self) -> None:
        self.assertEqual(
            resolve_pricing("claude-sonnet-4-5-20250929"), DEFAULT_PRICING["claude-sonnet-4"]
        )
        self.assertEqual(
            resolve_pricing("claude-3-5-sonnet-latest"), DEFAULT_PRICING["claude-3-5-sonnet"]
        )
        self.assertIsNone(resolve_pricing("llama-3"))  # unknown never guesses
        table = {"claude": ModelPricing(1.0, 2.0), "claude-sonnet": ModelPricing(3.0, 4.0)}
        self.assertEqual(resolve_pricing("claude-sonnet-4", table), ModelPricing(3.0, 4.0))

    @staticmethod
    def _claude_line(request_id, message_id, input_tokens, output_tokens, model="claude-sonnet-4-5"):
        return json.dumps(
            {
                "timestamp": "2026-12-29T10:00:00.000Z",
                "requestId": request_id,
                "message": {
                    "id": message_id,
                    "model": model,
                    "usage": {"input_tokens": input_tokens, "output_tokens": output_tokens},
                },
            }
        )

    def test_claude_code_jsonl_dedupes_streaming_repeats(self) -> None:
        lines = [
            self._claude_line("req_1", "msg_01", 10, 20),
            self._claude_line("req_1", "msg_01", 30, 45),  # streaming repeat: keep max
            self._claude_line("req_2", "msg_02", 8, 9),
            "{torn json",  # skipped
            json.dumps({"type": "user", "message": {"id": "m0", "usage": {}}}),  # no usage
        ]
        records = parse_claude_code_jsonl(lines, project="argus-tool")
        self.assertEqual(len(records), 2)
        streamed = max(records, key=lambda record: record.input_tokens)
        self.assertEqual((streamed.input_tokens, streamed.output_tokens), (30, 45))
        self.assertEqual(streamed.model, "claude-sonnet-4-5")
        self.assertEqual(streamed.day, "2026-12-29")
        self.assertEqual(streamed.project, "argus-tool")
        self.assertEqual(
            sum(r.input_tokens + r.output_tokens for r in records), 30 + 45 + 8 + 9
        )

    def test_codex_jsonl_dedupes_repeated_response_ids(self) -> None:
        lines = [
            json.dumps(
                {
                    "timestamp": "2026-12-29T11:00:00.000Z",
                    "model": "gpt-5",
                    "response": {"id": "resp_1", "usage": {"input_tokens": 100, "output_tokens": 40}},
                }
            ),
            json.dumps(
                {
                    "timestamp": "2026-12-29T11:00:00.000Z",
                    "model": "gpt-5",
                    "response": {"id": "resp_1", "usage": {"input_tokens": 150, "output_tokens": 60}},
                }
            ),
            json.dumps(
                {
                    "timestamp": "2026-12-29T11:01:00.000Z",
                    "response": {"id": "resp_2", "usage": {"input_tokens": 5, "output_tokens": 5}},
                }
            ),
        ]
        records = parse_codex_jsonl(lines, project="argus", default_model="gpt-5")
        self.assertEqual(len(records), 2)
        self.assertEqual(
            sorted((r.input_tokens, r.output_tokens) for r in records),
            [(5, 5), (150, 60)],
        )

    def test_summarize_usage_totals_per_day_per_project_and_cost(self) -> None:
        records = [
            UsageRecord(
                day="2026-12-28", project="argus-tool", model="claude-sonnet-4",
                input_tokens=2_000_000, output_tokens=1_000_000,
            ),
            UsageRecord(
                day="2026-12-29", project="argus-tool", model="claude-sonnet-4",
                input_tokens=1_000_000, output_tokens=0,
            ),
            UsageRecord(
                day="2026-12-29", project="side", model="gpt-5",
                input_tokens=500_000, output_tokens=500_000,
            ),
            UsageRecord(
                day="2026-12-29", project="side", model="mystery-model",
                input_tokens=999, output_tokens=1,
            ),
        ]
        summary = summarize_usage(records)

        self.assertEqual(summary.totals.input_tokens, 3_500_999)
        self.assertEqual(summary.totals.output_tokens, 1_500_001)
        self.assertEqual(summary.totals.total_tokens, 5_001_000)
        # claude-sonnet-4 (3.0/15.0 per Mtok) + gpt-5 (1.25/10.0); unknown model
        # prices at zero — never a guess.
        self.assertAlmostEqual(summary.totals.cost_usd, 21.0 + 3.0 + 5.625)

        self.assertEqual(set(summary.per_day), {"2026-12-28", "2026-12-29"})
        self.assertEqual(summary.per_day["2026-12-28"].total_tokens, 3_000_000)
        self.assertEqual(summary.per_day["2026-12-29"].total_tokens, 2_001_000)

        self.assertEqual(set(summary.per_project), {"argus-tool", "side"})
        self.assertAlmostEqual(summary.per_project["argus-tool"].cost_usd, 24.0)
        self.assertAlmostEqual(summary.per_project["side"].cost_usd, 5.625)


if __name__ == "__main__":
    unittest.main()
