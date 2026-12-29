"""Workstation module tests (M11) — mirrors of the Swift
``WorkstationHealthModuleTests``
(``macos/Packages/ArgusCore/Tests/ArgusCoreTests/WorkstationHealthModuleTests.swift``).

Pure parser contracts only: no subprocesses, no fixtures on disk
(ADR-0006) — malformed input must yield ``None``/defaults, never an
exception. Age math uses fixed UTC ``now`` values so results do not depend
on the host timezone or clock.
"""
import unittest
from datetime import datetime, timezone

from argus_linux.modules.workstation import (
    KIND_CERTIFICATE,
    KIND_PROVISIONING_PROFILE,
    PROVIDER_RESTIC,
    PROVIDER_TIME_MACHINE,
    BackupStatus,
    BuildTimingRecord,
    CertExpiryItem,
    RepoStatusSummary,
    ToolchainDriftItem,
    ToolchainVersion,
    WorkstationSnapshot,
    compute_toolchain_drift,
    parse_build_timing_line,
    parse_cert_expiry_date,
    parse_cert_expiry_lines,
    parse_git_porcelain_v2,
    parse_restic_snapshots_json,
    parse_rfc3339_timestamp,
    parse_timemachine_latest_backup,
    parse_toolchain_version,
)


def utc(year, month, day, hour=0, minute=0, second=0):
    return datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc)


DIRTY_PORCELAIN_OUTPUT = """# branch.oid 1234567890abcdef1234567890abcdef12345678
# branch.head main
# branch.upstream origin/main
# branch.ab +2 -1
1 .M N... 100644 100644 100644 111 222 docs/SYSTEM.md
1 .M N... 100644 100644 100644 333 444 TASTE.md
u N... 100644 100644 100644 555 666 untracked.swift
? scratch.md
"""

CERT_LINES_OUTPUT = (
    "Apple Development: Jerin (AB12CD34)\tnotAfter=Jan 15 12:00:00 2027 GMT\n"
    "iOS Distribution\t2027-06-01T00:00:00Z\n"
    "broken\tnot a date\n"
)


class WorkstationParsersTest(unittest.TestCase):
    # -- Toolchain versions ---------------------------------------------

    def test_toolchain_version_parsing_per_tool(self):
        swift = parse_toolchain_version(
            "swift",
            "swift-driver version: 1.168.6\n"
            "Apple Swift version 6.4.4 (swiftlang-...)\n"
            "Target: arm64-apple-macosx27.3.0\n",
        )
        self.assertEqual(swift.version, "6.4.4")

        node = parse_toolchain_version("node", "v22.3.0\n")
        self.assertEqual(node.version, "22.3.0")

        python = parse_toolchain_version("python3", "Python 3.12.4\n")
        self.assertEqual(python.version, "3.12.4")

        go = parse_toolchain_version("go", "go version go1.22.5 darwin/arm64\n")
        self.assertEqual(go.version, "1.22.5")

        rust = parse_toolchain_version("rustc", "rustc 1.79.0 (cf9afda 2024-06-17)\n")
        self.assertEqual(rust.version, "1.79.0")

        git = parse_toolchain_version("git", "git version 2.45.2 (Apple Git-154)\n")
        self.assertEqual(git.version, "2.45.2")

        docker = parse_toolchain_version("docker", "Docker version 26.1.4, build cb74dcd\n")
        self.assertEqual(docker.version, "26.1.4")

        brew = parse_toolchain_version("brew", "Homebrew 4.3.12\n")
        self.assertEqual(brew.version, "4.3.12")

        unknown = parse_toolchain_version("deno", "deno 1.44.0 (a5be45a)\nv8 12.6.228.9\n")
        self.assertEqual(unknown.version, "1.44.0")

        self.assertIsNone(parse_toolchain_version("swift", "not installed"))
        self.assertEqual(node.id, "node")

    def test_toolchain_drift_across_hosts(self):
        local = [
            ToolchainVersion(name="node", version="22.3.0"),
            ToolchainVersion(name="go", version="1.22.5"),
            ToolchainVersion(name="git", version="2.45.2"),
        ]
        remote_by_host = {
            "buildbox": [
                ToolchainVersion(name="node", version="22.3.0"),  # same → not drift
                ToolchainVersion(name="go", version="1.23.0"),  # drift
            ],
            "docker-host": [
                ToolchainVersion(name="git", version="2.44.0"),  # drift
                ToolchainVersion(name="docker", version="27.0.1"),  # absent locally → not drift
            ],
        }
        items = compute_toolchain_drift(local, remote_by_host)
        self.assertEqual([item.id for item in items], ["buildbox/go", "docker-host/git"])
        self.assertEqual(items[0].tool, "go")
        self.assertEqual(items[0].local_version, "1.22.5")
        self.assertEqual(items[0].remote_version, "1.23.0")
        self.assertEqual(items[1].tool, "git")
        self.assertEqual(items[1].remote_host, "docker-host")

    # -- Git porcelain v2 ------------------------------------------------

    def test_git_porcelain_v2_dirty_and_unpushed(self):
        summary = parse_git_porcelain_v2(
            DIRTY_PORCELAIN_OUTPUT, "/Users/jerin/Developer/argus-tool"
        )
        self.assertEqual(summary.id, "/Users/jerin/Developer/argus-tool")
        self.assertEqual(summary.name, "argus-tool")
        self.assertEqual(summary.branch, "main")
        self.assertEqual(summary.uncommitted_count, 4)
        self.assertEqual(summary.unpushed_count, 2)

    def test_git_porcelain_v2_detached_head(self):
        output = (
            "# branch.oid 1234567890abcdef1234567890abcdef12345678\n"
            "# branch.head (detached)\n"
            "# branch.ab +0 -0\n"
        )
        summary = parse_git_porcelain_v2(output, "/src/kernel")
        self.assertIsNone(summary.branch)
        self.assertEqual(summary.uncommitted_count, 0)
        self.assertEqual(summary.unpushed_count, 0)
        self.assertEqual(summary.name, "kernel")

    def test_git_porcelain_v2_clean(self):
        output = (
            "# branch.oid 1234567890abcdef1234567890abcdef12345678\n"
            "# branch.head main\n"
            "# branch.upstream origin/main\n"
            "# branch.ab +0 -0\n"
        )
        summary = parse_git_porcelain_v2(output, "/src/clean")
        self.assertEqual(summary.branch, "main")
        self.assertEqual(summary.uncommitted_count, 0)
        self.assertEqual(summary.unpushed_count, 0)

    # -- Credential expiry -------------------------------------------------

    def test_cert_expiry_date_parsing(self):
        expected = utc(2027, 1, 15, 12, 0, 0)

        self.assertEqual(parse_cert_expiry_date("notAfter=Jan 15 12:00:00 2027 GMT"), expected)
        self.assertEqual(parse_cert_expiry_date("notAfter=Jan  5 12:00:00 2027 GMT"), utc(2027, 1, 5, 12, 0, 0))
        self.assertEqual(parse_cert_expiry_date("2027-01-15T12:00:00Z"), expected)

        fractional = parse_cert_expiry_date("2027-01-15T12:00:00.123Z")
        self.assertIsNotNone(fractional)
        self.assertLess(abs((fractional - expected).total_seconds() - 0.123), 0.001)

        self.assertEqual(parse_cert_expiry_date("2027-01-15T13:00:00+01:00"), expected)
        self.assertIsNone(parse_cert_expiry_date("expires soon-ish"))

    def test_cert_expiry_lines_and_days_remaining(self):
        now = utc(2027, 1, 1)
        items = parse_cert_expiry_lines(CERT_LINES_OUTPUT, now=now)
        self.assertEqual(
            [item.name for item in items],
            ["Apple Development: Jerin (AB12CD34)", "iOS Distribution"],
        )
        self.assertEqual(items[0].kind, KIND_CERTIFICATE)
        self.assertEqual(items[0].id, "Apple Development: Jerin (AB12CD34)")
        self.assertEqual(items[0].days_remaining, 14)
        self.assertEqual(items[1].days_remaining, 151)

        profiles = parse_cert_expiry_lines(
            CERT_LINES_OUTPUT, kind=KIND_PROVISIONING_PROFILE, now=now
        )
        self.assertEqual([item.kind for item in profiles], [KIND_PROVISIONING_PROFILE] * 2)

    # -- Backups -----------------------------------------------------------

    def test_time_machine_latest_backup_from_path(self):
        now = utc(2026, 12, 31, 14, 5, 32)
        status = parse_timemachine_latest_backup(
            "/Volumes/Argus Backup/Backups.backupdb/jerin/2026-12-28-140532.backup\n",
            now=now,
        )
        self.assertEqual(status.provider, PROVIDER_TIME_MACHINE)
        self.assertEqual(status.last_backup_at, utc(2026, 12, 28, 14, 5, 32))
        self.assertEqual(status.age_days, 3.0)
        self.assertEqual(status.id, PROVIDER_TIME_MACHINE)

    def test_time_machine_latest_backup_bare_stamp(self):
        status = parse_timemachine_latest_backup(
            "2026-12-28-140532", now=utc(2026, 12, 31, 14, 5, 32)
        )
        self.assertEqual(status.last_backup_at, utc(2026, 12, 28, 14, 5, 32))
        self.assertEqual(status.age_days, 3.0)

    def test_time_machine_no_parsable_backup(self):
        status = parse_timemachine_latest_backup(
            "tmutil: no backups found.", now=utc(2027, 1, 1)
        )
        self.assertIsNone(status.last_backup_at)
        self.assertIsNone(status.age_days)
        self.assertEqual(status.detail, "tmutil: no backups found.")

    def test_restic_snapshots_latest_of_multiple(self):
        now = utc(2026, 12, 31, 14, 5, 32)
        payload = (
            '[{"time": "2026-12-20T10:00:00.123456+01:00"},'
            ' {"time": "2026-12-28T14:05:32Z"}]'
        )
        status = parse_restic_snapshots_json(payload, now=now)
        self.assertEqual(status.provider, PROVIDER_RESTIC)
        self.assertEqual(status.last_backup_at, utc(2026, 12, 28, 14, 5, 32))
        self.assertEqual(status.age_days, 3.0)
        self.assertEqual(status.detail, "2 snapshots")

        # Bytes input is accepted too.
        bytes_status = parse_restic_snapshots_json(payload.encode("utf-8"), now=now)
        self.assertEqual(bytes_status.detail, "2 snapshots")

    def test_restic_snapshots_empty_and_unparsable(self):
        empty = parse_restic_snapshots_json("[]", now=utc(2027, 1, 1))
        self.assertIsNone(empty.last_backup_at)
        self.assertEqual(empty.detail, "no snapshots")

        garbage = parse_restic_snapshots_json("{not json", now=utc(2027, 1, 1))
        self.assertIsNone(garbage.last_backup_at)
        self.assertEqual(garbage.detail, "unparsable snapshots")

    def test_rfc3339_timestamp_rejects_fractionless_offsets(self):
        self.assertEqual(parse_rfc3339_timestamp("2026-12-28T14:05:32Z"), utc(2026, 12, 28, 14, 5, 32))
        self.assertEqual(
            parse_rfc3339_timestamp("2026-12-28T15:05:32+01:00"), utc(2026, 12, 28, 14, 5, 32)
        )
        self.assertIsNone(parse_rfc3339_timestamp("yesterday"))

    # -- Build timings -----------------------------------------------------

    def test_build_timing_line_parsing(self):
        record = parse_build_timing_line(
            '{"id":"argus/test","project":"argus","command":"npm test",'
            '"durationSeconds":12.5,"succeeded":true,'
            '"timestamp":"2026-12-31T12:00:00Z"}'
        )
        self.assertEqual(record.id, "argus/test")
        self.assertEqual(record.project, "argus")
        self.assertEqual(record.command, "npm test")
        self.assertEqual(record.duration_seconds, 12.5)
        self.assertTrue(record.succeeded)
        self.assertEqual(record.timestamp, utc(2026, 12, 31, 12, 0, 0))

        without_id = parse_build_timing_line(
            '{"project":"argus","command":"npm run build","durationSeconds":3.5,'
            '"succeeded":false,"timestamp":"2026-12-31T12:00:00Z"}'
        )
        self.assertEqual(without_id.id, "argus/npm run build")

        self.assertIsNone(parse_build_timing_line('{"broken'))
        self.assertIsNone(parse_build_timing_line("   "))

    # -- Value types --------------------------------------------------------

    def test_value_type_ids(self):
        toolchain = ToolchainVersion(name="swift", version="6.4.4")
        self.assertEqual(toolchain.id, "swift")

        drift = ToolchainDriftItem(
            tool="go", local_version="1.22.5", remote_version="1.23.0", remote_host="buildbox"
        )
        self.assertEqual(drift.id, "buildbox/go")

        repo = RepoStatusSummary(
            name="argus-tool", path="/Users/jerin/Developer/argus-tool",
            branch="main", uncommitted_count=0, unpushed_count=0,
        )
        self.assertEqual(repo.id, "/Users/jerin/Developer/argus-tool")

        cert = CertExpiryItem(
            name="iOS Distribution", kind=KIND_CERTIFICATE,
            expires_at=utc(2027, 1, 1), days_remaining=0,
        )
        self.assertEqual(cert.id, "iOS Distribution")

        backup = BackupStatus(
            provider=PROVIDER_RESTIC, last_backup_at=None, age_days=None, detail="no snapshots"
        )
        self.assertEqual(backup.id, PROVIDER_RESTIC)

        timing = BuildTimingRecord(
            project="argus", command="npm test", duration_seconds=1.0,
            succeeded=True, timestamp=utc(2026, 12, 31),
        )
        self.assertEqual(timing.id, "argus/npm test")

    def test_workstation_snapshot_defaults(self):
        snapshot = WorkstationSnapshot(timestamp=utc(2027, 1, 1))
        self.assertEqual(snapshot.toolchains, [])
        self.assertEqual(snapshot.drift, [])
        self.assertEqual(snapshot.repos, [])
        self.assertEqual(snapshot.certs, [])
        self.assertEqual(snapshot.backups, [])
        self.assertEqual(snapshot.build_timings, [])
        self.assertEqual(snapshot.status, "ok")
        self.assertEqual(snapshot.summary, "")


if __name__ == "__main__":
    unittest.main()
