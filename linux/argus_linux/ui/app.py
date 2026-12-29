"""Argus GTK4 + libadwaita application (ADR-0006, docs/design/DESIGN.md §5.1).

Layout: ``AdwNavigationSplitView`` with the seven-section sidebar (Overview,
Hardware, Ports, Local AI, Updates, Remote / Host, Settings),
``AdwHeaderBar``, boxed-list preferences, ``.card`` KPI tiles, ``AdwToast``
results, and the system accent/dark preference via libadwaita named colours —
``style.css`` aliases those colours as Argus tokens (SYSTEM.md §7) and never
overrides the theme. Tray is a best-effort KDE StatusNotifierItem export
(GNOME shows no tray without an extension, which DESIGN.md §5.1 accepts).

Everything imports cleanly without PyGObject installed: ``main()`` prints an
install hint and exits 1, so tests, the CLI, and headless hosts are unaffected.
"""
from __future__ import annotations

import asyncio
import socket
import sys
import threading
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

try:  # optional [gui] extra — never required by core/CLI/server/tests
    import gi  # type: ignore

    gi.require_version("Gtk", "4.0")
    gi.require_version("Adw", "1")
    gi.require_version("Gdk", "4.0")
    from gi.repository import Adw, GLib, Gdk, Gio, Gtk  # type: ignore

    HAVE_GUI = True
except Exception:  # pragma: no cover — hit only without PyGObject/GTK typelibs
    gi = None
    Adw = None
    GLib = None
    Gdk = None
    Gio = None
    Gtk = None
    HAVE_GUI = False

APPLICATION_ID = "dev.argus.Argus"  # TODO(brand): finalize domain
STYLE_CSS_PATH = Path(__file__).with_name("style.css")  # the one theme file (SYSTEM.md §7)
MISSING_DEPS_MESSAGE = """\
Argus needs GTK 4 + libadwaita + PyGObject, which is not installed.

  Arch:     sudo pacman -S gtk4 libadwaita python-gobject
  Debian:   sudo apt install gir1.2-gtk-4.0 gir1.2-adw-1 python3-gi
  pip:      pip install 'argus-linux[gui]'
"""

PAGES: Tuple[Tuple[str, str], ...] = (
    ("overview", "Overview"),
    ("hardware", "Hardware"),
    ("ports", "Ports"),
    ("localai", "Local AI"),
    ("updates", "Updates"),
    ("remote", "Remote / Host"),
    ("settings", "Settings"),
)


def is_available() -> bool:
    return HAVE_GUI


# ---------------------------------------------------------------------------
# Best-effort KDE StatusNotifierItem tray (DESIGN.md §5.2). GNOME renders no
# tray without an extension, so failure here is silently acceptable.
# ---------------------------------------------------------------------------

SNI_XML = """
<node>
  <interface name='org.kde.StatusNotifierItem'>
    <property name='Category' type='s' access='read'/>
    <property name='Id' type='s' access='read'/>
    <property name='Title' type='s' access='read'/>
    <property name='Status' type='s' access='read'/>
    <property name='ItemIsMenu' type='b' access='read'/>
    <method name='Activate'>
      <arg type='i' name='x' direction='in'/>
      <arg type='i' name='y' direction='in'/>
    </method>
  </interface>
</node>
"""


class StatusNotifierItem:  # pragma: no cover — requires a Linux session bus
    def __init__(self, title: str, on_activate: Callable[[], None]) -> None:
        self._title = title
        self._on_activate = on_activate
        self._status = "Passive"

    def register(self) -> bool:
        try:
            node = Gio.DBusNodeInfo.new_for_xml(SNI_XML)
            bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
            bus.register_object(
                "/dev/argus/Tray",
                node.interfaces[0],
                self._handle_method_call,
                self._handle_get_property,
                None,
            )
            watcher = Gio.DBusProxy.new_sync(
                bus,
                Gio.DBusProxyFlags.NONE,
                None,
                "org.kde.StatusNotifierWatcher",
                "/StatusNotifierWatcher",
                "org.kde.StatusNotifierWatcher",
                None,
            )
            if watcher is None:
                return False
            watcher.call_sync(
                "RegisterStatusNotifierItem",
                GLib.Variant("(s)", ("dev.argus.Tray",)),
                Gio.DBusCallFlags.NONE,
                -1,
                None,
            )
            return True
        except Exception:
            return False

    def set_status(self, status: str) -> None:
        self._status = status

    def _handle_method_call(self, connection, sender, path, interface, method, parameters):
        if method == "Activate":
            self._on_activate()

    def _handle_get_property(self, connection, sender, path, interface, property_name):
        values = {
            "Category": "ApplicationStatus",
            "Id": "argus",
            "Title": self._title,
            "Status": self._status,
            "ItemIsMenu": False,
        }
        return GLib.Variant("s" if property_name != "ItemIsMenu" else "b", values[property_name])


if HAVE_GUI:

    class ArgusWindow(Adw.ApplicationWindow):
        def __init__(self, **kwargs: Any) -> None:
            super().__init__(**kwargs)
            self.set_title("Argus")
            self.set_default_size(1200, 800)

            # -- collectors keep state between ticks ------------------------
            from argus_linux.collectors import (
                CpuMemoryCollector,
                HardwareSensorCollector,
                NetworkCollector,
                collect_snapshot,
            )
            from argus_linux.ports import list_ports

            self._collect_snapshot = collect_snapshot
            self._list_ports = list_ports
            self._cpu_memory = CpuMemoryCollector()
            self._network = NetworkCollector()
            self._sensors = HardwareSensorCollector()
            self._server = None  # HostSyncServer when Host Mode is on
            self._server_thread: Optional[threading.Thread] = None

            self._overview_labels: Dict[str, Gtk.Label] = {}
            self._hardware_labels: Dict[str, Gtk.Label] = {}
            self._ports_list = Gtk.ListBox()
            self._ports_list.add_css_class("boxed-list")
            self._updates_label = Gtk.Label(label="No check run yet.")
            self._pairing_label = Gtk.Label(
                label="Host Mode is off.", wrap=True, xalign=0
            )
            self._pairing_label.add_css_class("monospace")

            self._toast_overlay = Adw.ToastOverlay()
            self._build_content()
            self.set_content(self._toast_overlay)

            GLib.timeout_add(1000, self._on_tick, None)
            self._on_tick(None)

        # -- layout ---------------------------------------------------------

        def _build_content(self) -> None:
            sidebar_list = Gtk.ListBox()
            sidebar_list.add_css_class("navigation-sidebar")
            stack = Gtk.Stack()
            for page_id, title in PAGES:
                row = Gtk.ListBoxRow(child=Gtk.Label(label=title, xalign=0))
                row.page_id = page_id
                sidebar_list.append(row)
                builder = getattr(self, f"_build_{page_id}_page")
                stack.add_titled(builder(), page_id, title)
            sidebar_list.connect(
                "row-selected",
                lambda box, row: stack.set_visible_child_name(row.page_id)
                if row is not None
                else None,
            )
            sidebar_list.select_row(sidebar_list.get_row_at_index(0))

            sidebar = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            sidebar.append(Adw.HeaderBar(show_title=False))
            sidebar.append(sidebar_list)

            content_header = Adw.HeaderBar()
            content_header.set_title_widget(Gtk.Label())

            content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            content.append(content_header)
            content.append(stack)

            split_view = Adw.NavigationSplitView(
                sidebar=Adw.NavigationPage(title="Argus", child=sidebar),
                content=Adw.NavigationPage(title="Argus", child=content),
            )
            self._apply_narrow_breakpoint(split_view)
            self._toast_overlay.set_child(split_view)

        def _apply_narrow_breakpoint(self, split_view: "Adw.NavigationSplitView") -> None:
            """Collapse the sidebar below 700px (DESIGN.md §5.1 adaptive rule)."""
            try:
                breakpoint = Adw.Breakpoint(
                    condition=Adw.BreakpointCondition.parse("max-width: 700sp")
                )
                breakpoint.add_setter(split_view, "collapsed", True)
                self.add_breakpoint(breakpoint)
            except Exception:
                pass  # older libadwaita — stay expanded

        def _page(self, child: "Gtk.Widget") -> "Gtk.Widget":
            scrolled = Gtk.ScrolledWindow()
            scrolled.set_child(child)
            scrolled.set_vexpand(True)
            return scrolled

        # -- pages -----------------------------------------------------------

        def _build_overview_page(self) -> "Gtk.Widget":
            from argus_linux.models import SystemSnapshot  # noqa: F401  (type docs)

            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            grid = Gtk.Grid()
            grid.set_row_spacing(12)
            grid.set_column_spacing(12)
            for index, key in enumerate(
                ("cpu", "memory", "net_in", "net_out", "pressure", "thermal")
            ):
                tile = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
                tile.add_css_class("card")
                caption = Gtk.Label(label=key.replace("_", " ").upper(), xalign=0)
                caption.add_css_class("caption")
                value = Gtk.Label(label="—", xalign=0)
                value.add_css_class("numeric")
                value.add_css_class("title-3")
                tile.append(caption)
                tile.append(value)
                grid.attach(tile, index % 3, index // 3, 1, 1)
                self._overview_labels[key] = value
            box.append(grid)
            return self._page(box)

        def _build_hardware_page(self) -> "Gtk.Widget":
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            for key, caption in (
                ("gpu", "GPU utilization"),
                ("thermal", "Thermals"),
                ("brightness", "Display brightness"),
                ("swap", "Swap in use"),
            ):
                group = Adw.PreferencesGroup(title=caption)
                row = Adw.ActionRow(title="—")
                row.value_label = Gtk.Label(label="—")
                row.value_label.add_css_class("numeric")
                row.add_suffix(row.value_label)
                group.add(row)
                box.append(group)
                self._hardware_labels[key] = row.value_label
            return self._page(box)

        def _build_ports_page(self) -> "Gtk.Widget":
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            refresh = Gtk.Button(label="Refresh")
            refresh.connect("clicked", lambda button: self._refresh_ports())
            box.append(refresh)
            box.append(self._ports_list)
            self._refresh_ports()
            return self._page(box)

        def _build_localai_page(self) -> "Gtk.Widget":
            # Engine telemetry ships in Milestone 9 (ROADMAP.md "Local AI
            # Station & Usage"); the section exists now so the sidebar already
            # matches SYSTEM.md §3.1. One factual sentence, no fake action.
            group = Adw.PreferencesGroup(title="Local AI")
            group.add(
                Adw.ActionRow(
                    title="Engine list arrives in Milestone 9",
                    subtitle=(
                        "Ollama, llama.cpp, LM Studio, MLX and vLLM with live "
                        "tok/s, resident models and memory."
                    ),
                )
            )

            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            box.append(group)
            return self._page(box)

        def _build_updates_page(self) -> "Gtk.Widget":
            from argus_linux.packages import check_outdated_packages

            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            check_button = Gtk.Button(label="Check for updates")
            check_button.connect(
                "clicked",
                lambda button: threading.Thread(
                    target=self._check_updates, daemon=True
                ).start(),
            )
            box.append(check_button)
            box.append(self._updates_label)
            return self._page(box)

        def _build_remote_page(self) -> "Gtk.Widget":
            group = Adw.PreferencesGroup(title="Host Mode (sync-v1)")
            host_switch = Adw.SwitchRow(title="Accept viewer connections")
            host_switch.connect("notify::active", self._on_host_mode_toggled)
            group.add(host_switch)

            copy_row = Adw.ActionRow(title="Pairing payload")
            copy_button = Gtk.Button(label="Copy")
            copy_button.add_css_class("flat")
            copy_button.connect("clicked", lambda button: self._copy_pairing())
            copy_row.add_suffix(copy_button)
            group.add(copy_row)
            group.add(Adw.ActionRow(title="JSON", child=self._pairing_label))

            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            box.append(group)
            return self._page(box)

        def _build_settings_page(self) -> "Gtk.Widget":
            group = Adw.PreferencesGroup(title="Analytics")
            opt_out = Adw.SwitchRow(
                title="Opt out of the anonymous active-device ping",
                subtitle="Payload is { install_id, platform } only (analytics-ping-v1).",
            )
            opt_out.set_active(self._config_read("analytics_opt_out") == "true")
            opt_out.connect("notify::active", self._on_opt_out_toggled)
            group.add(opt_out)

            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=12)
            box.append(group)
            return self._page(box)

        # -- behaviour ----------------------------------------------------------

        def _config_read(self, key: str) -> Optional[str]:
            try:
                from argus_linux.storage import MetricsStore

                with MetricsStore(MetricsStore.default_database_path()) as store:
                    return store.get_config(key)
            except Exception:
                return None

        def _config_write(self, key: str, value: str) -> None:
            try:
                from argus_linux.storage import MetricsStore

                with MetricsStore(MetricsStore.default_database_path()) as store:
                    store.set_config(key, value)
            except Exception:
                pass

        def _on_tick(self, _user_data: Any) -> bool:
            try:
                snapshot = self._collect_snapshot(
                    self._cpu_memory, self._network, self._sensors
                )
                self._overview_labels["cpu"].set_text(f"{snapshot.cpu.usage_percent:.1f} %")
                used = snapshot.memory.used_bytes / (1024 ** 3)
                total = snapshot.memory.total_bytes / (1024 ** 3)
                self._overview_labels["memory"].set_text(f"{used:.1f} / {total:.1f} GiB")
                self._overview_labels["pressure"].set_text(snapshot.memory.pressure)
                self._overview_labels["net_in"].set_text(
                    f"{snapshot.network.bytes_per_second_in / 1024:.1f} KiB/s"
                )
                self._overview_labels["net_out"].set_text(
                    f"{snapshot.network.bytes_per_second_out / 1024:.1f} KiB/s"
                )
                self._overview_labels["thermal"].set_text(
                    f"{snapshot.thermal.celsius:.1f} °C"
                    if snapshot.thermal
                    else "n/a"
                )
                self._hardware_labels["gpu"].set_text(
                    f"{snapshot.gpu.usage_percent:.1f} %" if snapshot.gpu else "n/a"
                )
                self._hardware_labels["thermal"].set_text(
                    f"{snapshot.thermal.sensor}: {snapshot.thermal.celsius:.1f} °C"
                    if snapshot.thermal
                    else "n/a"
                )
                self._hardware_labels["brightness"].set_text(
                    f"{snapshot.brightness.level * 100:.0f} %"
                    if snapshot.brightness
                    else "n/a"
                )
                self._hardware_labels["swap"].set_text(
                    f"{self._cpu_memory.read_swap_used_bytes() / (1024 ** 2):.0f} MiB"
                )
            except Exception:
                pass  # a failed tick must never take the UI down
            return GLib.SOURCE_CONTINUE

        def _refresh_ports(self) -> None:
            while self._ports_list.get_first_child() is not None:
                self._ports_list.remove(self._ports_list.get_first_child())
            try:
                entries = self._list_ports()
            except Exception:
                entries = []
            if not entries:
                self._ports_list.append(
                    Gtk.ListBoxRow(child=Gtk.Label(label="No listening sockets.", xalign=0))
                )
                return
            for entry in entries:
                project = f" — {entry.project}" if entry.project else ""
                self._ports_list.append(
                    Gtk.ListBoxRow(
                        child=Gtk.Label(
                            label=f"{entry.transport} :{entry.port}  {entry.process_name}{project}",
                            xalign=0,
                        )
                    )
                )

        def _check_updates(self) -> None:
            from argus_linux.packages import check_outdated_packages

            try:
                packages = asyncio.run(check_outdated_packages())
                text = (
                    "\n".join(
                        f"{package.name}: {package.installed_version} → {package.current_version}"
                        for package in packages
                    )
                    or "Everything up to date."
                )
            except Exception as error:
                text = f"Check failed: {error}"
            GLib.idle_add(lambda: self._updates_label.set_text(text) or False)

        def _on_host_mode_toggled(self, row: "Adw.SwitchRow", _param: Any) -> None:
            if row.get_active():
                self._start_host_mode()
            else:
                self._stop_host_mode()

        def _start_host_mode(self) -> None:
            from argus_linux.sync_server import HostSyncServer

            self._stop_host_mode()

            def run() -> None:
                server = HostSyncServer(host_display_name=socket.gethostname())
                self._server = server
                try:
                    asyncio.run(_serve_and_report(server, self._pairing_label))
                finally:
                    self._server = None

            self._server_thread = threading.Thread(target=run, daemon=True)
            self._server_thread.start()

        def _stop_host_mode(self) -> None:
            server, self._server = self._server, None
            if server is not None:
                server.request_stop()
                self._pairing_label.set_text("Host Mode is off.")

        def _toast(self, message: str) -> None:
            self._toast_overlay.add_toast(Adw.Toast.new(message))

        def _copy_pairing(self) -> None:
            payload = self._pairing_label.get_text()
            try:
                self.get_display().get_clipboard().set_text(payload)
                self._toast("Pairing payload copied")
            except Exception:
                pass

        def _on_opt_out_toggled(self, row: "Adw.SwitchRow", _param: Any) -> None:
            self._config_write("analytics_opt_out", "true" if row.get_active() else "false")

    async def _serve_and_report(server: "HostSyncServer", label: "Gtk.Label") -> None:  # pragma: no cover
        """Run the host server until asked to stop; mirror the payload into the UI."""
        await server.start()
        payload = server.pairing_payload()
        GLib.idle_add(lambda: label.set_text(payload.to_compact_json()) or False)
        await server.wait_for_stop()

    class ArgusApplication(Adw.Application):
        def __init__(self) -> None:
            super().__init__(application_id=APPLICATION_ID)

        def do_activate(self) -> None:  # noqa: N802 (PyGObject override)
            self._load_theme()
            window = self.props.active_window or ArgusWindow(application=self)
            window.present()
            tray = StatusNotifierItem("Argus", window.present)
            if tray.register():  # KDE Plasma; GNOME has no tray by default
                tray.set_status("Active")

        @staticmethod
        def _load_theme() -> None:
            """Load the single Argus token file (SYSTEM.md §7). Best effort:
            a display-less session or unreadable file never blocks startup."""
            display = Gdk.Display.get_default()
            if display is None:
                return
            provider = Gtk.CssProvider()
            try:
                provider.load_from_path(str(STYLE_CSS_PATH))
            except Exception:
                return
            Gtk.StyleContext.add_provider_for_display(
                display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )


def main(argv: Optional[List[str]] = None) -> int:
    if not HAVE_GUI:
        print(MISSING_DEPS_MESSAGE, file=sys.stderr)
        return 1
    application = ArgusApplication()
    return application.run(sys.argv if argv is None else argv)
