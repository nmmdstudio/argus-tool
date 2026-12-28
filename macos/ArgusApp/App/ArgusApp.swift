import AppKit
import SwiftUI

/// Single-binary host for both the menu-bar agent and the dashboard window (ADR-001).
@main
struct ArgusApp: App {
    @NSApplicationDelegateAdaptor(ArgusAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Argus Dashboard", id: "dashboard") {
            DashboardView(runtime: appDelegate.runtime)
        }
        .defaultSize(width: 1200, height: 800)
    }
}

@MainActor
final class ArgusAppDelegate: NSObject, NSApplicationDelegate {
    let runtime = AppRuntime()
    private var statusBarController: StatusBarController?
    private var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        runtime.start()

        let controller = StatusBarController(runtime: runtime) { [weak self] in
            self?.showDashboardWindow()
        }
        controller.install()
        statusBarController = controller

        // Start in menu-bar-only mode when launched without opening the dashboard,
        // or show the dashboard if a window is already visible.
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                self?.syncActivationPolicy()
            }
        }
        syncActivationPolicy()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
        statusBarController?.uninstall()
        runtime.shutdown()
    }

    private func showDashboardWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let dashboardWindow = NSApp.windows.first(where: { $0.title == "Argus Dashboard" }) {
            dashboardWindow.makeKeyAndOrderFront(nil)
        } else {
            // Re-open the SwiftUI window scene if closed.
            let hosting = NSHostingController(rootView: DashboardView(runtime: runtime))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Argus Dashboard"
            window.setContentSize(NSSize(width: 1200, height: 800))
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func syncActivationPolicy() {
        let hasVisibleDashboard = NSApp.windows.contains {
            $0.title == "Argus Dashboard" && $0.isVisible
        }
        NSApp.setActivationPolicy(hasVisibleDashboard ? .regular : .accessory)
    }
}
