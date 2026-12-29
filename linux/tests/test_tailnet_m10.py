"""Milestone 10 tailnet module tests (Linux parity): status/ping parsing,
action helpers, Wake-on-LAN safety, and the ROADMAP M10 exit criterion — a
40-peer tailnet parses in under 100 ms. Mirrors the Swift
``TailnetModuleTests`` case for case.
"""

import unittest
from datetime import datetime, timezone
from time import perf_counter

from argus_linux.modules.tailnet import (
    PATH_DERP,
    PATH_DIRECT,
    PATH_OFFLINE,
    PATH_SELF,
    TailnetPeer,
    build_magic_packet,
    is_wol_allowed,
    normalize_mac,
    parse_ping_output,
    parse_status_json,
    ssh_command,
)

PAIRED_IP = "100.101.102.13"  # host-03's IPv4 in the generated fixture


def status_payload(peer_count: int) -> dict:
    """Deterministic `tailscale status --json` payload: every third peer is
    direct (CurAddr), the next third DERP-relayed, the last third offline;
    peer 3 carries a real key expiry."""
    peers = {}
    for index in range(peer_count):
        peers["%02x" % (index % 256) * 32] = {
            "ID": str(1000 + index),
            "HostName": "host-%02d" % index,
            "DNSName": "host-%02d.tail1234.ts.net." % index,
            "OS": ["macOS", "linux", "Windows"][index % 3],
            "TailscaleIPs": ["100.101.102.%d" % (index + 10), "fd7a:115c:a1e0::%d" % index],
            "Online": index % 3 != 2,
            "CurAddr": "192.168.1.%d:41641" % (index + 1) if index % 3 == 0 else "",
            "Relay": "fra" if index % 3 == 1 else "",
            "KeyExpiry": "2027-06-01T12:00:00Z" if index == 3 else "0001-01-01T00:00:00Z",
            "ExitNode": index == 0,
            "ExitNodeOption": index % 5 == 0,
        }
    return {
        "BackendState": "Running",
        "MagicDNSSuffix": "tail1234.ts.net",
        "CurrentTailnet": {"Name": "jerin-labs.github.ts.net"},
        "Self": {
            "ID": "self",
            "HostName": "this-mac",
            "DNSName": "this-mac.tail1234.ts.net.",
            "OS": "macOS",
            "TailscaleIPs": ["100.64.0.1"],
            "Online": True,
            "CurAddr": "",
            "Relay": "",
            "KeyExpiry": "0001-01-01T00:00:00Z",
            "ExitNode": False,
            "ExitNodeOption": False,
        },
        "Peer": peers,
    }


def peer(host_name, ips, dns_name="studio.tail1234.ts.net"):
    return TailnetPeer(
        id="node-%s" % host_name,
        host_name=host_name,
        dns_name=dns_name,
        os="macOS",
        tailscale_ips=tuple(ips),
        path=PATH_DIRECT,
    )


class ParseStatusJsonTests(unittest.TestCase):
    def test_classifies_paths_counts_and_self_node(self) -> None:
        snapshot = parse_status_json(
            status_payload(40),
            paired_host_ips={PAIRED_IP},
            timestamp=datetime(2026, 12, 29, 12, 0, 0, tzinfo=timezone.utc),
        )
        # Generated fixture: thirds are direct / DERP / offline.
        self.assertEqual(len(snapshot.peers), 40)
        self.assertEqual(snapshot.online_count, 27)
        self.assertEqual(snapshot.direct_count, 14)
        self.assertEqual(snapshot.derp_count, 13)
        self.assertEqual(snapshot.backend_state, "Running")
        self.assertEqual(snapshot.tailnet_name, "jerin-labs.github.ts.net")
        self.assertEqual(snapshot.timestamp, datetime(2026, 12, 29, 12, 0, 0, tzinfo=timezone.utc))

        # Self node: always online, "self" path, never counted in the totals.
        self.assertIsNotNone(snapshot.self_node)
        self.assertTrue(snapshot.self_node.is_self)
        self.assertEqual(snapshot.self_node.path, PATH_SELF)
        self.assertEqual(snapshot.self_node.host_name, "this-mac")

        # Peers are sorted by host name; paths follow the classification.
        self.assertEqual(snapshot.peers[0].host_name, "host-00")
        self.assertEqual(snapshot.peers[0].path, PATH_DIRECT)
        self.assertTrue(snapshot.peers[0].is_exit_node)
        self.assertTrue(snapshot.peers[0].is_exit_node_option)
        self.assertEqual(snapshot.peers[1].path, PATH_DERP)
        self.assertEqual(snapshot.peers[1].relay_region, "fra")
        self.assertEqual(snapshot.peers[2].path, PATH_OFFLINE)

        # Trailing dot trimmed from the MagicDNS name.
        self.assertEqual(snapshot.peers[0].dns_name, "host-00.tail1234.ts.net")

    def test_marks_argus_hosts_and_key_expiry(self) -> None:
        snapshot = parse_status_json(status_payload(6), paired_host_ips={PAIRED_IP})
        by_name = {p.host_name: p for p in snapshot.peers}
        self.assertTrue(by_name["host-03"].has_argus)
        self.assertFalse(by_name["host-00"].has_argus)
        # Tailscale's zero expiry parses as None; a real one round-trips.
        self.assertIsNone(by_name["host-00"].key_expiry)
        self.assertEqual(
            by_name["host-03"].key_expiry,
            datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc),
        )
        # Status never carries latency.
        self.assertIsNone(by_name["host-00"].latency_ms)

    def test_empty_and_malformed_payloads_never_crash(self) -> None:
        empty = parse_status_json({})
        self.assertEqual(empty.peers, ())
        self.assertEqual(empty.backend_state, "")
        self.assertIsNone(empty.self_node)
        self.assertIsNone(empty.tailnet_name)
        junk = parse_status_json({"Peer": {"key": "not-a-dict", "other": {"HostName": "h"}}})
        self.assertEqual(len(junk.peers), 1)
        self.assertEqual(junk.peers[0].host_name, "h")


class ParsePingOutputTests(unittest.TestCase):
    def test_handles_direct_and_derp_forms(self) -> None:
        direct = parse_ping_output(
            "pong from studio (100.101.102.103) via 192.168.1.5:41641 in 2.4ms\n"
        )
        self.assertEqual(direct, (PATH_DIRECT, 2.4, None))

        derp = parse_ping_output("pong from studio (100.101.102.103) via DERP(fra) in 18.2ms\n")
        self.assertEqual(derp, (PATH_DERP, 18.2, "fra"))

        # A ping upgrades DERP -> direct mid-flight: the last pong wins.
        upgraded = parse_ping_output(
            "pong from studio (100.101.102.103) via DERP(fra) in 18.2ms\n"
            "pong from studio (100.101.102.103) via 192.168.1.5:41641 in 2.4ms\n"
        )
        self.assertEqual(upgraded, (PATH_DIRECT, 2.4, None))

        # No pong line (timeout / failure) -> offline with None values.
        self.assertEqual(parse_ping_output("ping failed: no answer\n"), (PATH_OFFLINE, None, None))


class ActionHelperTests(unittest.TestCase):
    def test_ssh_command_prefers_ipv4_and_honours_user(self) -> None:
        dual_stack = peer("studio", ["fd7a:115c:a1e0::1", "100.101.102.103"])
        self.assertEqual(ssh_command(dual_stack), "ssh 100.101.102.103")
        self.assertEqual(ssh_command(dual_stack, user="jerin"), "ssh jerin@100.101.102.103")

        v6_only = peer("studio", ["fd7a:115c:a1e0::1"])
        self.assertEqual(ssh_command(v6_only), "ssh fd7a:115c:a1e0::1")

        no_ips = peer("studio", [])
        self.assertEqual(ssh_command(no_ips), "ssh studio.tail1234.ts.net")


class WakeOnLANTests(unittest.TestCase):
    def test_normalize_mac_accepts_colon_and_dash_forms(self) -> None:
        self.assertEqual(normalize_mac("aa:bb:cc:dd:ee:ff"), "AA:BB:CC:DD:EE:FF")
        self.assertEqual(normalize_mac("AA-BB-CC-DD-EE-FF"), "AA:BB:CC:DD:EE:FF")
        self.assertIsNone(normalize_mac("AA:BB:CC:DD:EE"))
        self.assertIsNone(normalize_mac("AA:BB:CC:DD:EE:GG"))
        self.assertIsNone(normalize_mac("aabbccddeeff"))  # separated form only

    def test_build_magic_packet_is_exactly_102_bytes(self) -> None:
        packet = build_magic_packet("aa:bb:cc:dd:ee:ff")
        self.assertEqual(len(packet), 102)
        self.assertEqual(packet[:6], b"\xff" * 6)
        mac = bytes.fromhex("AABBCCDDEEFF")
        self.assertEqual(packet[6:12], mac)
        self.assertEqual(packet[-6:], mac)
        with self.assertRaises(ValueError):
            build_magic_packet("not-a-mac")

    def test_is_wol_allowed_normalizes_both_sides(self) -> None:
        self.assertTrue(is_wol_allowed("aa:bb:cc:dd:ee:ff", ["AA:BB:CC:DD:EE:FF"]))
        self.assertTrue(is_wol_allowed("AA-BB-CC-DD-EE-FF", ["aa:bb:cc:dd:ee:ff"]))
        self.assertFalse(is_wol_allowed("11:22:33:44:55:66", ["AA:BB:CC:DD:EE:FF"]))
        self.assertFalse(is_wol_allowed("garbage", ["AA:BB:CC:DD:EE:FF"]))


class PerformanceTests(unittest.TestCase):
    def test_parsing_40_peers_completes_under_100_milliseconds(self) -> None:
        payload = status_payload(40)
        start = perf_counter()
        snapshot = parse_status_json(payload)
        elapsed = perf_counter() - start
        self.assertEqual(len(snapshot.peers), 40)
        self.assertLess(elapsed, 0.100)  # ROADMAP M10 exit criterion


if __name__ == "__main__":
    unittest.main()
