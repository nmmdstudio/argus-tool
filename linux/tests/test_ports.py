"""Port scanning, project resolution, and termination-guard tests (ADR-0004)."""

import os
import tempfile
import unittest
from pathlib import Path

from argus_linux.ports import (
    TerminationDecision,
    evaluate_termination,
    inode_to_pids,
    list_listening_sockets,
    list_ports,
    parse_proc_net_table,
    resolve_project_name,
    terminate_process,
)

TCP_HEADER = (
    "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   "
    "uid  timeout inode\n"
)


def tcp_row(local: str, rem: str, state: str, uid: int, inode: int) -> str:
    return (
        f"   0: {local} {rem} {state} 00000000:00000000 00:00000000 00000000     "
        f"{uid}        0 {inode} 1 0000000000000000 100 0 0 10 0\n"
    )


class ProcNetTableTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.proc = Path(self._tmp.name) / "proc"

    def test_tcp_listen_rows_only(self) -> None:
        table = self.proc / "net" / "tcp"
        table.parent.mkdir(parents=True, exist_ok=True)
        table.write_text(
            TCP_HEADER
            + tcp_row("0100007F:1F90", "00000000:0000", "0A", 1000, 4321)  # 127.0.0.1:8080
            + tcp_row("00000000:0CEA", "00000000:0000", "0A", 0, 8765)     # 0.0.0.0:3306
            + tcp_row("0100007F:0016", "0100007F:9C4A", "01", 1000, 9999)  # ESTABLISHED — skip
        )
        sockets = parse_proc_net_table(table, "tcp", family=4)
        self.assertEqual(len(sockets), 2)
        self.assertEqual(sockets[0].local_address, "127.0.0.1")
        self.assertEqual(sockets[0].port, 8080)
        self.assertEqual(sockets[0].inode, 4321)
        self.assertEqual(sockets[0].uid, 1000)
        self.assertEqual(sockets[1].local_address, "0.0.0.0")
        self.assertEqual(sockets[1].port, 3306)

    def test_udp_bound_rows_only(self) -> None:
        table = self.proc / "net" / "udp"
        table.parent.mkdir(parents=True, exist_ok=True)
        table.write_text(
            TCP_HEADER
            + tcp_row("0100007F:0035", "00000000:0000", "07", 1000, 5432)  # 127.0.0.1:53
            + tcp_row("00000000:0000", "00000000:0000", "07", 1000, 6666)  # unbound — skip
        )
        sockets = parse_proc_net_table(table, "udp", family=4)
        self.assertEqual([socket.port for socket in sockets], [53])

    def test_tcp6_little_endian_ipv6(self) -> None:
        table = self.proc / "net" / "tcp6"
        table.parent.mkdir(parents=True, exist_ok=True)
        table.write_text(
            TCP_HEADER
            + tcp_row(
                "00000000000000000000000001000000:0016",
                "00000000000000000000000000000000:0000",
                "0A",
                1000,
                2222,
            )
        )
        sockets = parse_proc_net_table(table, "tcp", family=6)
        self.assertEqual(len(sockets), 1)
        self.assertEqual(sockets[0].local_address, "::1")
        self.assertEqual(sockets[0].port, 22)

    def test_list_listening_sockets_sorted(self) -> None:
        net = self.proc / "net"
        net.mkdir(parents=True, exist_ok=True)
        (net / "tcp").write_text(
            TCP_HEADER + tcp_row("00000000:0CEA", "00000000:0000", "0A", 0, 8765)
        )
        (net / "udp").write_text(
            TCP_HEADER + tcp_row("0100007F:0035", "00000000:0000", "07", 1000, 5432)
        )
        sockets = list_listening_sockets(self.proc)
        self.assertEqual(
            [(socket.transport, socket.port) for socket in sockets],
            [("udp", 53), ("tcp", 3306)],
        )


class InodePidMappingTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.proc = Path(self._tmp.name) / "proc"

    def _link_fd(self, pid: int, fd: int, target: str) -> None:
        fd_dir = self.proc / str(pid) / "fd"
        fd_dir.mkdir(parents=True, exist_ok=True)
        os.symlink(target, str(fd_dir / str(fd)))

    def test_inode_to_pid_and_non_socket_targets(self) -> None:
        self._link_fd(123, 3, "socket:[4321]")
        self._link_fd(456, 7, "socket:[8765]")
        self._link_fd(456, 8, "socket:[9999]")
        self._link_fd(789, 3, "pipe:[123]")  # not a socket
        (self.proc / "self").mkdir()  # non-numeric entries are skipped
        self.assertEqual(
            inode_to_pids(self.proc), {4321: 123, 8765: 456, 9999: 456}
        )

    def test_list_ports_resolves_process_and_project(self) -> None:
        net = self.proc / "net"
        net.mkdir(parents=True, exist_ok=True)
        (net / "tcp").write_text(
            TCP_HEADER
            + tcp_row("0100007F:1F90", "00000000:0000", "0A", 1000, 4321)
            + tcp_row("00000000:0CEA", "00000000:0000", "0A", 1000, 8765)
        )
        self._link_fd(123, 3, "socket:[4321]")
        self._link_fd(456, 7, "socket:[8765]")

        (self.proc / "123" / "comm").parent.mkdir(parents=True, exist_ok=True)
        (self.proc / "123" / "comm").write_text("node\n")
        (self.proc / "456" / "comm").write_text("mysqld\n")

        # node runs from a git repo named "webapp"; mysqld from a plain dir.
        projects = Path(self._tmp.name) / "projects"
        webapp = projects / "webapp"
        (webapp / ".git").mkdir(parents=True)
        plain = projects / "plain"
        plain.mkdir()
        os.symlink(str(webapp), str(self.proc / "123" / "cwd"))
        os.symlink(str(plain), str(self.proc / "456" / "cwd"))

        entries = list_ports(self.proc)
        self.assertEqual(len(entries), 2)
        by_port = {entry.port: entry for entry in entries}
        self.assertEqual(by_port[8080].pid, 123)
        self.assertEqual(by_port[8080].process_name, "node")
        self.assertEqual(by_port[8080].project, "webapp")
        self.assertEqual(by_port[3306].pid, 456)
        self.assertEqual(by_port[3306].project, None)


class ProjectResolutionTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)

    def test_nearest_manifest_wins(self) -> None:
        base = self.root / "a" / "b" / "c" / "d"
        base.mkdir(parents=True)
        (self.root / "a" / "b" / "package.json").write_text("{}")
        self.assertEqual(resolve_project_name(base), "b")

    def test_git_directory_manifest(self) -> None:
        repo = self.root / "repo" / "nested" / "deep"
        repo.mkdir(parents=True)
        (self.root / "repo" / ".git").mkdir()
        self.assertEqual(resolve_project_name(repo), "repo")

    def test_no_manifest_returns_none(self) -> None:
        deep = self.root
        for index in range(15):
            deep = deep / f"level{index}"
        deep.mkdir(parents=True)
        self.assertIsNone(resolve_project_name(deep, max_depth=12))
        # A manifest within the walk depth is still found.
        (deep.parent / "Cargo.toml").write_text("[package]")
        self.assertEqual(resolve_project_name(deep, max_depth=12), deep.parent.name)


class TerminationGuardTests(unittest.TestCase):
    CURRENT_UID = 1000
    SELF_PID = 999

    def test_pid_one_and_self_are_blocked(self) -> None:
        for pid in (0, 1, self.SELF_PID):
            self.assertEqual(
                evaluate_termination(
                    pid, "anything", self.CURRENT_UID, self.CURRENT_UID, self.SELF_PID
                ),
                TerminationDecision.BLOCKED,
            )

    def test_unknown_or_other_uid_is_blocked(self) -> None:
        self.assertEqual(
            evaluate_termination(500, "node", None, self.CURRENT_UID, self.SELF_PID),
            TerminationDecision.BLOCKED,
        )
        self.assertEqual(
            evaluate_termination(500, "node", -1, self.CURRENT_UID, self.SELF_PID),
            TerminationDecision.BLOCKED,
        )
        self.assertEqual(
            evaluate_termination(500, "node", 0, self.CURRENT_UID, self.SELF_PID),
            TerminationDecision.BLOCKED,
        )

    def test_own_dev_server_is_allowed(self) -> None:
        self.assertEqual(
            evaluate_termination(500, "node", self.CURRENT_UID, self.CURRENT_UID, self.SELF_PID),
            TerminationDecision.ALLOWED,
        )

    def test_critical_daemons_require_confirmation(self) -> None:
        for name in (
            "systemd",
            "init",
            "gnome-shell",
            "kwin_wayland",
            "Xorg",
            "sshd",
            "NetworkManager",
            "dbus-daemon",
            "pipewire",
            "argus",
        ):
            self.assertEqual(
                evaluate_termination(
                    500, name, self.CURRENT_UID, self.CURRENT_UID, self.SELF_PID
                ),
                TerminationDecision.REQUIRES_CONFIRMATION,
                name,
            )

    def test_terminate_blocked_never_signals(self) -> None:
        # PID 1 exists on every POSIX system — the guard must raise before kill.
        with self.assertRaises(PermissionError):
            terminate_process(1, "systemd")

    def test_terminate_confirmation_required_never_signals(self) -> None:
        with self.assertRaises(PermissionError):
            terminate_process(
                12345,
                "gnome-shell",
                owner_uid=os.getuid(),
                current_uid=os.getuid(),
                self_pid=os.getpid(),
            )


if __name__ == "__main__":
    unittest.main()
