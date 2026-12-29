"""Milestone 12 digest module tests (Linux parity): forecast alerts, the
notification budget gate (quiet hours, mutes, snoozes, opt-in digest, at
most one non-critical per week), the benchmark note, and the Markdown
exports — asserted against the ROADMAP Do / Never table. Mirrors the Swift
``DigestModuleTests`` case for case.
"""

import unittest
from datetime import datetime

from argus_linux.modules.digest import (
    DELIVER,
    KIND_BACKUP_STALE,
    KIND_CERT_EXPIRY,
    KIND_DISK_FULL,
    SUPPRESSED_DISABLED,
    SUPPRESSED_MUTED,
    SUPPRESSED_QUIET_HOURS,
    SUPPRESSED_SNOOZED,
    SUPPRESSED_WEEKLY_BUDGET,
    BackupAgeInput,
    CertExpiryInput,
    DiskForecastInput,
    HardwareHealthTrend,
    MachineSpecCard,
    QuietHoursPolicy,
    build_weekly_digest,
    compose_benchmark_delta_note,
    evaluate_notification_delivery,
    generate_forecast_alerts,
    is_within_quiet_hours,
    render_machine_spec_card_markdown,
    render_weekly_digest_markdown,
)

BANNED_WORDS = ["streak", "xp", "badge", "leaderboard", "miss you"]


def at(hour, minute=0, day=29):
    return datetime(2026, 12, day, hour, minute)


def banned_words_found(text):
    """Banned words matched as whole words (so 'expires' never trips 'xp');
    multi-word phrases like 'miss you' stay substring matches."""
    lowered = text.lower()
    tokens = lowered.split()
    found = []
    for word in BANNED_WORDS:
        if " " in word:
            if word in lowered:
                found.append(word)
        elif word in tokens:
            found.append(word)
    return found


class ForecastAlertsTests(unittest.TestCase):
    def test_generated_for_unhealthy_items_only(self) -> None:
        alerts = generate_forecast_alerts(
            volumes=[
                DiskForecastInput("Macintosh HD", "/", 8.6),
                DiskForecastInput("Data", "/Volumes/data", 45),
            ],
            certs=[
                CertExpiryInput("iOS Distribution", 5),
                CertExpiryInput("Developer ID Application", 90),
            ],
            backups=[
                BackupAgeInput("Time Machine", 3.0),
                BackupAgeInput("restic", 0.5),
            ],
        )
        # Three unhealthy items; healthy ones ignored.
        self.assertEqual(len(alerts), 3)
        self.assertEqual([a.kind for a in alerts], [KIND_DISK_FULL, KIND_CERT_EXPIRY, KIND_BACKUP_STALE])
        self.assertEqual(
            [a.message for a in alerts],
            ["Disk full in ~9 days", "Cert expires in 5 days", "Backup 3 days old"],
        )
        self.assertEqual(
            [a.target for a in alerts],
            ["Macintosh HD", "iOS Distribution", "Time Machine"],
        )
        self.assertEqual(
            [a.id for a in alerts],
            ["disk:/", "cert:iOS Distribution", "backup:Time Machine"],
        )
        self.assertEqual([a.days_remaining for a in alerts], [8.6, 5.0, 3.0])
        # Every alert carries an action and a stated reason (M12 rule).
        self.assertTrue(all(a.action_label for a in alerts))
        self.assertTrue(all(a.reason for a in alerts))
        # Calm copy: none of the banned words.
        self.assertEqual(banned_words_found(" ".join(a.message for a in alerts)), [])

    def test_already_full_disk_and_expired_cert_use_plain_facts(self) -> None:
        alerts = generate_forecast_alerts(
            volumes=[DiskForecastInput("Macintosh HD", "/", -1.2)],
            certs=[CertExpiryInput("Old cert", -2)],
            backups=[],
        )
        self.assertEqual([a.message for a in alerts], ["Disk full", "Cert expired"])


class QuietHoursTests(unittest.TestCase):
    def test_wrap_around_and_same_day_windows(self) -> None:
        policy = QuietHoursPolicy()  # 22 -> 7
        self.assertTrue(is_within_quiet_hours(at(23), policy))
        self.assertTrue(is_within_quiet_hours(at(6, 59), policy))
        self.assertFalse(is_within_quiet_hours(at(7), policy))
        self.assertFalse(is_within_quiet_hours(at(14), policy))

        same_day = QuietHoursPolicy(is_enabled=True, start_hour=13, end_hour=15)
        self.assertTrue(is_within_quiet_hours(at(14), same_day))
        self.assertFalse(is_within_quiet_hours(at(12), same_day))
        self.assertFalse(is_within_quiet_hours(at(15), same_day))

        # Equal start/end means never quiet; disabled is never quiet.
        degenerate = QuietHoursPolicy(is_enabled=True, start_hour=20, end_hour=20)
        self.assertFalse(is_within_quiet_hours(at(23), degenerate))
        disabled = QuietHoursPolicy(is_enabled=False)
        self.assertFalse(is_within_quiet_hours(at(23), disabled))


class DeliveryGateTests(unittest.TestCase):
    def test_snooze_suppresses_only_the_snoozed_alert_until_expiry(self) -> None:
        policy = QuietHoursPolicy(snoozed_until_by_id={"disk:/": at(18)})
        args = (policy, 0)  # policy, sent-count
        self.assertEqual(
            evaluate_notification_delivery("disk:/", KIND_DISK_FULL, False, at(14), *args),
            SUPPRESSED_SNOOZED,
        )
        self.assertEqual(
            evaluate_notification_delivery("disk:/", KIND_DISK_FULL, False, at(19), *args),
            DELIVER,
        )
        self.assertEqual(
            evaluate_notification_delivery("cert:Old cert", KIND_CERT_EXPIRY, False, at(14), *args),
            DELIVER,
        )

    def test_muted_kinds_suppress_the_whole_kind(self) -> None:
        policy = QuietHoursPolicy(muted_kinds={KIND_DISK_FULL})
        self.assertEqual(
            evaluate_notification_delivery("disk:/", KIND_DISK_FULL, False, at(14), policy, 0),
            SUPPRESSED_MUTED,
        )
        self.assertEqual(
            evaluate_notification_delivery("cert:Old cert", KIND_CERT_EXPIRY, False, at(14), policy, 0),
            DELIVER,
        )

    def test_weekly_digest_requires_opt_in_and_defaults_off(self) -> None:
        self.assertEqual(
            evaluate_notification_delivery(
                "weekly-digest", "weeklyDigest", False, at(14), QuietHoursPolicy(), 0, is_weekly_digest=True
            ),
            SUPPRESSED_DISABLED,
        )
        self.assertEqual(
            evaluate_notification_delivery(
                "weekly-digest",
                "weeklyDigest",
                False,
                at(14),
                QuietHoursPolicy(weekly_digest_opt_in=True),
                0,
                is_weekly_digest=True,
            ),
            DELIVER,
        )

    def test_forecast_switch_suppresses_non_critical_only(self) -> None:
        policy = QuietHoursPolicy(forecast_alerts_enabled=False)
        self.assertEqual(
            evaluate_notification_delivery("disk:/", KIND_DISK_FULL, False, at(14), policy, 0),
            SUPPRESSED_DISABLED,
        )
        # Critical alerts ignore the forecast switch, quiet hours, and budget.
        self.assertEqual(
            evaluate_notification_delivery(
                "disk:/", KIND_DISK_FULL, True, at(23), QuietHoursPolicy(forecast_alerts_enabled=False), 99
            ),
            DELIVER,
        )

    def test_notification_budget_delivers_exactly_one_non_critical_per_week(self) -> None:
        """Five non-critical forecast alerts across a 7-day window under the
        default policy: exactly one delivers, four hit the weekly budget."""
        delivered = 0
        suppressed_as_budget = 0
        sent_last_7_days = 0
        for day in range(22, 27):
            decision = evaluate_notification_delivery(
                "disk:/alert-%d" % day,
                KIND_DISK_FULL,
                False,
                at(14, day=day),  # outside quiet hours
                QuietHoursPolicy(),  # max_non_critical_per_week = 1
                sent_last_7_days,
            )
            if decision == DELIVER:
                delivered += 1
                sent_last_7_days += 1
            else:
                self.assertEqual(decision, SUPPRESSED_WEEKLY_BUDGET)
                suppressed_as_budget += 1
        self.assertEqual(delivered, 1)
        self.assertEqual(suppressed_as_budget, 4)

    def test_quiet_hours_suppress_non_critical_before_the_budget(self) -> None:
        self.assertEqual(
            evaluate_notification_delivery("disk:/", KIND_DISK_FULL, False, at(23), QuietHoursPolicy(), 0),
            SUPPRESSED_QUIET_HOURS,
        )


class BenchmarkDeltaNoteTests(unittest.TestCase):
    def test_formats_and_filters_noise(self) -> None:
        self.assertEqual(
            compose_benchmark_delta_note("Ollama 0.8", 100, "Ollama 0.9", 112.4, "M4 Max"),
            "M4 Max decode +12% after Ollama 0.9",
        )
        self.assertEqual(
            compose_benchmark_delta_note("Ollama 0.9", 100, "llama.cpp b4", 87.6, "M4 Max"),
            "M4 Max decode -12% after llama.cpp b4",
        )
        self.assertIsNone(compose_benchmark_delta_note("Ollama 0.9", 0, "Ollama 0.9", 100, "M4 Max"))
        self.assertIsNone(compose_benchmark_delta_note("Ollama 0.9", 100, "Ollama 0.9.1", 100.4, "M4 Max"))


class ExportTests(unittest.TestCase):
    def test_weekly_digest_report_and_markdown(self) -> None:
        report = build_weekly_digest(
            week_start=at(12, day=22),
            week_end=at(12, day=28),
            build_hours=41.5,
            total_tokens=1_204_556,
            estimated_cost_usd=21.0,
            hottest_machine="M4 Max",
            peak_temp_c=84.2,
            biggest_cache_growth_name="Docker",
            biggest_cache_growth_bytes=12_884_901_888,  # 12 GiB
            benchmark_delta_note="M4 Max decode +12% after Ollama 0.9",
            hardware_health=HardwareHealthTrend(
                battery_cycle_count=310,
                battery_health_percent=92,
                ssd_wear_percent=4,
                fan_active_hours_7d=3.2,
            ),
            events_count=3,
        )
        self.assertEqual(report.build_hours, 41.5)
        self.assertEqual(report.total_tokens, 1_204_556)
        self.assertEqual(report.events_count, 3)
        self.assertTrue(any("41.5 build hours" in h for h in report.highlights))
        self.assertTrue(any("1204556 tokens" in h for h in report.highlights))
        self.assertTrue(any("Hottest machine: M4 Max" in h for h in report.highlights))
        self.assertTrue(any("M4 Max decode +12%" in h for h in report.highlights))

        markdown = render_weekly_digest_markdown(report)
        self.assertIn("# Weekly Digest", markdown)
        self.assertIn("Dec 22", markdown)
        self.assertIn("Build hours: 41.5", markdown)
        self.assertIn("M4 Max decode +12% after Ollama 0.9", markdown)
        self.assertIn("12.0 GiB", markdown)
        self.assertIn("Turn off in Settings", markdown)
        self.assertEqual(banned_words_found(markdown), [])

    def test_machine_spec_card_markdown(self) -> None:
        card = MachineSpecCard(
            host_name="mac-studio",
            os_version="macOS 26.2",
            cpu_summary="Apple M4 Max, 12-core CPU",
            memory_gb=64,
            gpu_summary="40-core GPU",
            engines_summary=["Ollama 0.9", "llama.cpp b4"],
            generated_at=at(12),
        )
        markdown = render_machine_spec_card_markdown(card)
        self.assertIn("# Machine Spec Card — mac-studio", markdown)
        self.assertIn("macOS 26.2", markdown)
        self.assertIn("Apple M4 Max, 12-core CPU", markdown)
        self.assertIn("64 GB memory", markdown)
        self.assertIn("40-core GPU", markdown)
        self.assertIn("Ollama 0.9, llama.cpp b4", markdown)
        self.assertIn("2026-12-29", markdown)
        self.assertEqual(banned_words_found(markdown), [])


if __name__ == "__main__":
    unittest.main()
