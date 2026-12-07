import AppKit
import SwiftUI
import ApplicationServices

@main
struct ClipRewindApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panelController: HistoryPanelController!
    private var monitor: ClipboardMonitor!
    private var screenshotMonitor: ScreenshotFileMonitor!
    private let shortcutManager = ShortcutManager.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        LaunchAtLoginManager.shared.applyPreference()
        ClipRewindDiagnostics.log("app.launch version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown") bundle=\(Bundle.main.bundleIdentifier ?? "unknown") pid=\(ProcessInfo.processInfo.processIdentifier) path=\(Bundle.main.bundlePath) accessibility=\(AXIsProcessTrusted()) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
        let store = HistoryStore()
        store.load()
        monitor = ClipboardMonitor(store: store)
        screenshotMonitor = ScreenshotFileMonitor(store: store)
        panelController = HistoryPanelController(store: store, monitor: monitor)
        monitor.start()
        screenshotMonitor.start()
        shortcutManager.start { [weak self] in self?.panelController.toggle() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "ClipRewind")
        statusItem.button?.toolTip = "ClipRewind clipboard history"
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Clipboard History", action: #selector(openHistory), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        menu.addItem(withTitle: "Open Diagnostic Log", action: #selector(openDiagnosticLog), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ClipRewind", action: #selector(quit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        LaunchAtLoginManager.shared.refreshStatus()
    }

    @objc private func openHistory() { panelController.show() }
    @objc private func openSettings() { panelController.showSettings() }
    @objc private func openDiagnosticLog() { NSWorkspace.shared.open(ClipRewindDiagnostics.logURL) }
    @objc private func quit() { NSApp.terminate(nil) }
}




