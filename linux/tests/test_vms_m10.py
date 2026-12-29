"""Milestone 10 vms module tests: the pure-stdlib limactl / colima /
multipass / virsh parsers over injected fixtures (ADR-0006: everything runs
offline on any POSIX host). Fixtures mirror the Swift ``VMsModuleTests``.

Imported from the submodule directly: ``argus_linux.modules.__init__`` is
owned by another track, so this file does not rely on its re-exports.
"""

import json
import unittest

from argus_linux.modules.vms import (
    PROVIDER_COLIMA,
    PROVIDER_LIMA,
    PROVIDER_LIBVIRT,
    PROVIDER_MULTIPASS,
    parse_colima_status,
    parse_limactl_list,
    parse_multipass_list,
    parse_virsh_list,
)


class LimaParserTests(unittest.TestCase):
    def test_ndjson(self) -> None:
        text = "\n".join(
            [
                json.dumps(
                    {
                        "name": "default",
                        "status": "Running",
                        "cpus": 4,
                        "memory": 8_589_934_592,
                        "disk": 21_474_836_480,
                    }
                ),
                json.dumps(
                    {
                        "name": "old",
                        "status": "Stopped",
                        "cpus": 2,
                        "memory": 2_147_483_648,
                        "disk": 10_737_418_240,
                    }
                ),
                json.dumps({"status": "Running"}),  # no name -> skipped
                "not json",
                "",
            ]
        )
        vms = parse_limactl_list(text)
        self.assertEqual(len(vms), 2)
        self.assertEqual(vms[0].id, "default")
        self.assertEqual(vms[0].provider, PROVIDER_LIMA)
        self.assertEqual(vms[0].state, "running")
        self.assertEqual(vms[0].cpus, 4)
        self.assertEqual(vms[0].memory_bytes, 8_589_934_592)
        self.assertEqual(vms[0].disk_bytes, 21_474_836_480)
        self.assertEqual(vms[1].state, "stopped")

    def test_json_array_form(self) -> None:
        text = json.dumps(
            [{"name": "default", "status": "Running", "cpus": 2, "memory": 1024, "disk": 2048}]
        )
        vms = parse_limactl_list(text)
        self.assertEqual(len(vms), 1)
        self.assertEqual(vms[0].name, "default")
        self.assertEqual(vms[0].cpus, 2)
        self.assertEqual(vms[0].memory_bytes, 1024)

    def test_malformed_input_never_raises(self) -> None:
        self.assertEqual(parse_limactl_list(""), [])
        self.assertEqual(parse_limactl_list("garbage"), [])
        self.assertEqual(parse_limactl_list("[not json"), [])
        self.assertEqual(parse_limactl_list('{"a": 1}'), [])  # no name
        self.assertEqual(parse_limactl_list("[1, 2, 3]"), [])  # non-dict entries


class ColimaParserTests(unittest.TestCase):
    def test_running_with_stats(self) -> None:
        vms = parse_colima_status(
            {"cpu": 4, "memory": 8_589_934_592, "disk": 107_374_182_400, "runtime": "running"}
        )
        self.assertEqual(len(vms), 1)
        self.assertEqual(vms[0].id, "colima")
        self.assertEqual(vms[0].provider, PROVIDER_COLIMA)
        self.assertEqual(vms[0].state, "running")
        self.assertEqual(vms[0].cpus, 4)
        self.assertEqual(vms[0].memory_bytes, 8_589_934_592)
        self.assertEqual(vms[0].disk_bytes, 107_374_182_400)

    def test_not_running_counts_as_stopped(self) -> None:
        vms = parse_colima_status({"runtime": "none"})
        self.assertEqual(len(vms), 1)
        self.assertEqual(vms[0].state, "stopped")
        # "status" key is accepted as an alias of "runtime".
        self.assertEqual(parse_colima_status({"status": "running"})[0].state, "running")

    def test_malformed_input_never_raises(self) -> None:
        self.assertEqual(parse_colima_status("not a dict"), [])
        self.assertEqual(parse_colima_status(None), [])
        self.assertEqual(parse_colima_status({}), [])
        self.assertEqual(parse_colima_status([]), [])


class MultipassParserTests(unittest.TestCase):
    def test_list_with_addresses_and_states(self) -> None:
        payload = {
            "list": [
                {"name": "primary", "state": "Running", "ipv4": ["10.0.2.15", "192.168.64.2"]},
                {"name": "dev", "state": "Stopped", "ipv4": []},
                {"name": "old", "state": "Suspended"},
                {"name": "booting", "state": "Starting", "ipv4": [""]},
                {"state": "Running"},  # no name -> skipped
            ]
        }
        vms = parse_multipass_list(payload)
        self.assertEqual(len(vms), 4)
        self.assertEqual(vms[0].address, "10.0.2.15")  # first non-empty ipv4
        self.assertEqual(vms[0].state, "running")
        self.assertEqual(vms[0].provider, PROVIDER_MULTIPASS)
        self.assertIsNone(vms[1].address)
        self.assertEqual(vms[1].state, "stopped")
        self.assertEqual(vms[2].state, "suspended")
        self.assertEqual(vms[3].state, "unknown")  # "Starting" is not settled
        self.assertIsNone(vms[3].address)  # empty string is not an address

    def test_malformed_input_never_raises(self) -> None:
        self.assertEqual(parse_multipass_list("not a dict"), [])
        self.assertEqual(parse_multipass_list({}), [])
        self.assertEqual(parse_multipass_list({"list": {}}), [])
        self.assertEqual(parse_multipass_list({"list": ["junk", 42]}), [])


class VirshParserTests(unittest.TestCase):
    def test_table_with_header_and_separator(self) -> None:
        text = (
            " Id   Name          State\n"
            "-------------------------\n"
            " 1    vm1           running\n"
            " -    dev box       shut off\n"
            " -    old           paused\n"
            " -    crashed-one   crashed\n"
        )
        vms = parse_virsh_list(text)
        self.assertEqual(len(vms), 4)
        self.assertEqual(vms[0].id, "vm1")
        self.assertEqual(vms[0].provider, PROVIDER_LIBVIRT)
        self.assertEqual(vms[0].state, "running")
        # Names with single spaces survive the 2+-space column split.
        self.assertEqual(vms[1].name, "dev box")
        self.assertEqual(vms[1].state, "stopped")  # "shut off" maps to stopped
        self.assertEqual(vms[2].state, "paused")
        self.assertEqual(vms[3].state, "unknown")  # "crashed" is not guessed

    def test_malformed_input_never_raises(self) -> None:
        self.assertEqual(parse_virsh_list(""), [])
        self.assertEqual(parse_virsh_list("garbage"), [])
        self.assertEqual(parse_virsh_list(" Id   Name   State\n"), [])
        self.assertEqual(parse_virsh_list(" 1    only-two\n"), [])


if __name__ == "__main__":
    unittest.main()
