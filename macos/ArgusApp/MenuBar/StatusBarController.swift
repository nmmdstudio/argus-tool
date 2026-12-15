import AppKit

/// Owns the NSStatusItem: live-rendered compact stat icons (CPU, RAM, Net, Temp)
/// plus the quick-glance popover wiring.
///
/// TODO(M2):
///  - create the NSStatusItem with variable length; render live CPU/RAM/Net/Temp
///    text via a button backed by an NSHostingView (1–2s updates, no flicker)
///  - show/hide individual icons based on user settings
///  - menu-bar hiding resilience: recreate the status item when
///    NSApplication.didChangeScreenParametersNotification fires or the item vanishes
///  - left-click toggles QuickPopoverView; right-click opens a small menu
///    (Dashboard…, Settings…, Quit)
///  - stay inside the ROADMAP M2 budget: < 1.5% idle CPU, < 50 MB RSS —
///    batch UI updates, never redraw per sample
@MainActor
final class StatusBarController {
    private var statusItem: NSStatusItem?

    /// Create and install the status item. Safe to call repeatedly (idempotent).
    func install() {
        // TODO(M2): statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    }

    /// Remove the status item (e.g. user hides all icons).
    func uninstall() {
        statusItem = nil
    }
}
