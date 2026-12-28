import AppKit
import SwiftUI

/// Owns the NSStatusItem with live monospaced telemetry, a 360×560 quick-glance popover,
/// and a right-click context menu.
@MainActor
final class StatusBarController: NSObject {
    private let runtime: AppRuntime
    private let openDashboard: () -> Void

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var updateTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?

    init(runtime: AppRuntime, openDashboard: @escaping () -> Void) {
        self.runtime = runtime
        self.openDashboard = openDashboard
        super.init()
        configurePopover()
    }

    /// Create and install the status item. Safe to call repeatedly (idempotent).
    func install() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = item.button {
                button.image = NSImage(
                    systemSymbolName: "gauge.with.dots.needle.67percent",
                    accessibilityDescription: "Argus"
                )
                button.imagePosition = .imageLeading
                button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                button.title = " Argus"
                button.target = self
                button.action = #selector(handleStatusClick(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
            statusItem = item
        }

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.ensureVisible()
                }
            }
        }

        if updateTask == nil {
            updateTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.refreshTitle()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        refreshTitle()
    }

    /// Remove the status item and stop periodic updates.
    func uninstall() {
        updateTask?.cancel()
        updateTask = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func configurePopover() {
        popover.contentSize = NSSize(width: 360, height: 560)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: QuickPopoverView(runtime: runtime) { [weak self] in
                self?.popover.performClose(nil)
                self?.openDashboard()
            }
        )
    }

    private func ensureVisible() {
        if statusItem == nil {
            install()
        } else {
            statusItem?.isVisible = true
            refreshTitle()
        }
    }

    private func refreshTitle() {
        guard let button = statusItem?.button else { return }
        button.title = " \(runtime.menuBarSummary)"
    }

    @objc private func handleStatusClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(relativeTo: sender)
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu(from: sender)
        } else {
            togglePopover(relativeTo: sender)
        }
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        let dashboardItem = NSMenuItem(title: "Open Dashboard", action: #selector(menuOpenDashboard), keyEquivalent: "d")
        dashboardItem.target = self
        menu.addItem(dashboardItem)

        let hostTitle = runtime.isHostModeEnabled ? "Disable Host Mode" : "Enable Host Mode"
        let hostItem = NSMenuItem(title: hostTitle, action: #selector(menuToggleHostMode), keyEquivalent: "")
        hostItem.target = self
        menu.addItem(hostItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Argus", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func menuOpenDashboard() {
        openDashboard()
    }

    @objc private func menuToggleHostMode() {
        runtime.setHostMode(enabled: !runtime.isHostModeEnabled)
    }

    @objc private func menuQuit() {
        runtime.shutdown()
        NSApp.terminate(nil)
    }
}
