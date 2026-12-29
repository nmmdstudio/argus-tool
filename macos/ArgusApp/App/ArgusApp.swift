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

        Settings {
            SettingsContentView(runtime: appDelegate.runtime)
                .frame(width: 520, height: 420)
        }
        .commands {
            CommandMenu("Argus") {
                Button("Command Palette") {
                    appDelegate.showDashboardWindow()
                    appDelegate.runtime.isCommandPalettePresented = true
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }
    }
}

@MainActor
final class ArgusAppDelegate: NSObject, NSApplicationDelegate {
    let runtime = AppRuntime()
    private var statusBarController: StatusBarController?
    private var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Screenshot mode (Milestone 8 TASTE.md workflow): render deterministic
        // light/dark shots of the dashboard + popover, then exit.
        let arguments = ProcessInfo.processInfo.arguments
        if let flagIndex = arguments.firstIndex(of: "--render-screenshots"),
           arguments.indices.contains(flagIndex + 1) {
            renderScreenshots(toDirectory: arguments[flagIndex + 1])
            return
        }

        runtime.start()

        let controller = StatusBarController(runtime: runtime) { [weak self] in
            self?.showDashboardWindow()
        }
        controller.install()
        statusBarController = controller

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

    func showDashboardWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let dashboardWindow = NSApp.windows.first(where: { $0.title == "Argus Dashboard" }) {
            dashboardWindow.makeKeyAndOrderFront(nil)
        } else {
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

    // MARK: - Screenshot rendering (`--render-screenshots <dir>`)

    private func renderScreenshots(toDirectory path: String) {
        let directory = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        runtime.seedDemoSnapshotForScreenshots()

        let dashboard = NSSize(width: 1200, height: 800)
        render(
            DashboardView(runtime: runtime),
            size: dashboard,
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-dashboard-light.png")
        )
        render(
            DashboardView(runtime: runtime),
            size: dashboard,
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-dashboard-dark.png")
        )

        let popover = NSSize(width: 360, height: 560)
        render(
            QuickPopoverView(runtime: runtime, openDashboard: {}),
            size: popover,
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-popover-light.png")
        )
        render(
            QuickPopoverView(runtime: runtime, openDashboard: {}),
            size: popover,
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-popover-dark.png")
        )
        render(
            LocalAIView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-localai-light.png")
        )
        render(
            LocalAIView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-localai-dark.png")
        )
        render(
            UsageView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-usage-light.png")
        )
        render(
            UsageView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-usage-dark.png")
        )
        render(
            ContainersVMsView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-containers-light.png")
        )
        render(
            ContainersVMsView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-containers-dark.png")
        )
        render(
            TailnetView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-tailnet-light.png")
        )
        render(
            TailnetView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-tailnet-dark.png")
        )
        render(
            WorkstationView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-workstation-light.png")
        )
        render(
            WorkstationView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-workstation-dark.png")
        )
        render(
            StorageView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-storage-light.png")
        )
        render(
            StorageView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-storage-dark.png")
        )
        render(
            WeeklyDigestView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .aqua,
            colorScheme: .light,
            to: directory.appendingPathComponent("mac-weekly-light.png")
        )
        render(
            WeeklyDigestView(runtime: runtime),
            size: NSSize(width: 960, height: 720),
            appearance: .darkAqua,
            colorScheme: .dark,
            to: directory.appendingPathComponent("mac-weekly-dark.png")
        )

        NSApp.terminate(nil)
    }

    /// Offscreen render: host the view in a borderless window pinned to the
    /// requested appearance (forced via `NSAppearance` **and** the SwiftUI
    /// environment — the environment is what reliably drives `colorScheme`
    /// for an unordered window), then rasterize via `cacheDisplay`.
    private func render<V: View>(
        _ view: V,
        size: NSSize,
        appearance name: NSAppearance.Name,
        colorScheme: ColorScheme,
        to url: URL
    ) {
        let previousAppearance = NSApp.appearance
        NSApp.appearance = NSAppearance(named: name)
        defer { NSApp.appearance = previousAppearance }

        let hostingView = NSHostingView(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, colorScheme)
                .background(ArgusTheme.surfaceBase)
        )
        hostingView.setFrameSize(size)
        hostingView.appearance = NSAppearance(named: name)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: name)
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        window.orderFrontRegardless()

        // A few runloop turns let SwiftUI settle layout and rasterize charts
        // before the synchronous capture.
        for _ in 0..<3 {
            hostingView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else { return }
        if let targetAppearance = NSAppearance(named: name) {
            targetAppearance.performAsCurrentDrawingAppearance {
                hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            }
        } else {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        }
        guard let cgImage = rep.cgImage else { return }
        let image = NSImage(cgImage: cgImage, size: size)
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
