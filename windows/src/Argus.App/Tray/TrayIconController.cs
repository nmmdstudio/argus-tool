using System.Runtime.InteropServices;

namespace Argus.App.Tray;

/// <summary>Context-menu commands raised by the tray icon.</summary>
public enum TrayMenuCommand
{
    OpenDashboard,
    Settings,
    Quit,
}

/// <summary>
/// System-tray icon via Win32 <c>Shell_NotifyIcon</c> interop — WinUI 3 has
/// no tray API (DESIGN.md §3.2). Owns a message-only window on the UI thread
/// (the XAML DispatcherQueue pumps Win32 messages), raises left-click
/// (flyout) and right-click (menu) events, and removes the icon on dispose.
/// </summary>
public sealed class TrayIconController : IDisposable
{
    private const uint WM_APP = 0x8000;
    private const uint TrayCallbackMessage = WM_APP + 1;
    private const uint WM_DESTROY = 0x0002;
    private const uint WM_LBUTTONUP = 0x0202;
    private const uint WM_RBUTTONUP = 0x0205;
    private static readonly IntPtr HwndMessage = new(-3); // message-only window

    private const uint NIM_ADD = 0x00000000;
    private const uint NIM_DELETE = 0x00000002;
    private const uint NIF_MESSAGE = 0x00000001;
    private const uint NIF_ICON = 0x00000002;
    private const uint NIF_TIP = 0x00000004;

    private const uint MF_STRING = 0x00000000;
    private const uint MF_SEPARATOR = 0x00000800;
    private const uint TPM_RETURNCMD = 0x0100;
    private const uint TPM_RIGHTBUTTON = 0x0002;

    private const uint MENU_OPEN_DASHBOARD = 1;
    private const uint MENU_SETTINGS = 2;
    private const uint MENU_QUIT = 3;

    private readonly WndProcDelegate _wndProc;
    private IntPtr _windowHandle;
    private ushort _classAtom;
    private bool _initialized;
    private bool _disposed;

    public Action<int, int>? FlyoutRequested { get; init; }

    public Action? OpenDashboardRequested { get; init; }

    public Action? SettingsRequested { get; init; }

    public Action? QuitRequested { get; init; }

    public TrayIconController() => _wndProc = WndProc;

    /// <summary>Creates the message window and adds the tray icon. UI thread only.</summary>
    public void Initialize()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (_initialized)
        {
            return;
        }
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        var className = $"ArgusTrayIconClass_{Environment.ProcessId}";
        var wndClass = new WNDCLASSW
        {
            lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_wndProc),
            lpszClassName = className,
            hInstance = GetModuleHandle(null),
        };
        _classAtom = RegisterClassW(ref wndClass);
        if (_classAtom == 0)
        {
            return; // already running or class registration failed — tray is a bonus
        }

        _windowHandle = CreateWindowExW(
            dwExStyle: 0,
            lpClassName: className,
            lpWindowName: "Argus Tray",
            dwStyle: 0,
            x: 0, y: 0, nWidth: 0, nHeight: 0,
            hWndParent: HwndMessage, // message-only: never shown
            hMenu: IntPtr.Zero,
            hInstance: wndClass.hInstance,
            lpParam: IntPtr.Zero);
        if (_windowHandle == IntPtr.Zero)
        {
            return;
        }

        // v0.1 uses the standard application icon; a branded .ico lands with
        // the packaging pass (ADR-0005 follow-up).
        var icon = LoadIcon(IntPtr.Zero, new IntPtr(32512 /* IDI_APPLICATION */));
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _windowHandle,
            uID = 1,
            uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage = TrayCallbackMessage,
            hIcon = icon,
            szTip = "Argus",
        };
        _initialized = Shell_NotifyIconW(NIM_ADD, ref data);
    }

    private nint WndProc(nint hwnd, uint message, nint wParam, nint lParam)
    {
        if (message == TrayCallbackMessage)
        {
            var mouseMessage = (uint)(lParam & 0xFFFF);
            switch (mouseMessage)
            {
                case WM_LBUTTONUP:
                    GetCursorPos(out var point);
                    FlyoutRequested?.Invoke(point.X, point.Y);
                    break;

                case WM_RBUTTONUP:
                    ShowContextMenu();
                    break;
            }
        }
        else if (message == WM_DESTROY)
        {
            RemoveTrayIcon();
        }
        return DefWindowProcW(hwnd, message, wParam, lParam);
    }

    private void ShowContextMenu()
    {
        GetCursorPos(out var point);
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero)
        {
            return;
        }
        try
        {
            _ = AppendMenuW(menu, MF_STRING, MENU_OPEN_DASHBOARD, "Open Dashboard");
            _ = AppendMenuW(menu, MF_STRING, MENU_SETTINGS, "Settings");
            _ = AppendMenuW(menu, MF_SEPARATOR, 0, null);
            _ = AppendMenuW(menu, MF_STRING, MENU_QUIT, "Quit Argus");

            // The window must be foreground for the menu to dismiss on click-away.
            _ = SetForegroundWindow(_windowHandle);
            var command = TrackPopupMenu(
                menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.X, point.Y, 0, _windowHandle, IntPtr.Zero);
            switch (command)
            {
                case MENU_OPEN_DASHBOARD:
                    OpenDashboardRequested?.Invoke();
                    break;
                case MENU_SETTINGS:
                    SettingsRequested?.Invoke();
                    break;
                case MENU_QUIT:
                    QuitRequested?.Invoke();
                    break;
            }
        }
        finally
        {
            _ = DestroyMenu(menu);
        }
    }

    private void RemoveTrayIcon()
    {
        if (!_initialized || _windowHandle == IntPtr.Zero)
        {
            return;
        }
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _windowHandle,
            uID = 1,
        };
        _ = Shell_NotifyIconW(NIM_DELETE, ref data);
        _initialized = false;
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        if (!OperatingSystem.IsWindows())
        {
            return;
        }
        RemoveTrayIcon();
        if (_windowHandle != IntPtr.Zero)
        {
            _ = DestroyWindow(_windowHandle);
            _windowHandle = IntPtr.Zero;
        }
        if (_classAtom != 0)
        {
            var moduleHandle = GetModuleHandle(null);
            _ = UnregisterClassW(_classAtom, moduleHandle);
            _classAtom = 0;
        }
        GC.SuppressFinalize(this);
    }

    // MARK: - Win32 interop

    private delegate nint WndProcDelegate(nint hwnd, uint message, nint wParam, nint lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WNDCLASSW
    {
        public uint style;
        public nint lpfnWndProc;
        public int cbClsExtra;
        public int cbWndExtra;
        public nint hInstance;
        public nint hIcon;
        public nint hCursor;
        public nint hbrBackground;
        [MarshalAs(UnmanagedType.LPWStr)] public string? lpszMenuName;
        [MarshalAs(UnmanagedType.LPWStr)] public string lpszClassName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public nint hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public nint hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string szTip;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("shell32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIconW(uint message, ref NOTIFYICONDATAW data);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern ushort RegisterClassW(ref WNDCLASSW wndClass);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern nint CreateWindowExW(
        uint dwExStyle,
        [MarshalAs(UnmanagedType.LPWStr)] string lpClassName,
        [MarshalAs(UnmanagedType.LPWStr)] string lpWindowName,
        uint dwStyle,
        int x, int y, int nWidth, int nHeight,
        nint hWndParent,
        nint hMenu,
        nint hInstance,
        nint lpParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint DefWindowProcW(nint hwnd, uint message, nint wParam, nint lParam);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyWindow(nint hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern short UnregisterClassW(ushort atom, nint instance);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern nint GetModuleHandle(string? moduleName);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint LoadIcon(nint instance, nint iconName);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out POINT point);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint CreatePopupMenu();

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AppendMenuW(nint menu, uint flags, uint itemId, string? itemText);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int TrackPopupMenu(
        nint menu, uint flags, int x, int y, int reserved, nint hwnd, nint rect);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyMenu(nint menu);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint hwnd);
}
