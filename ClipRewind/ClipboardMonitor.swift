import AppKit
import ApplicationServices
import os

enum ClipRewind2Diagnostics {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.claudio.cliprewind", category: "diagnostics")
    private static let formatter = ISO8601DateFormatter()
    private static let fileLock = NSLock()

    static var logURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipRewind2", isDirectory: true)
            .appendingPathComponent("diagnostics.log")
    }

    static func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
        fileLock.lock()
        defer { fileLock.unlock() }
        do {
            let url = logURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let line = "\(formatter.string(from: Date())) \(message)\n"
            let data = Data(line.utf8)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            logger.error("Could not append diagnostic log: \(error.localizedDescription, privacy: .public)")
        }
    }
}

enum AccessibilityPermission {
    private static let didRequestKey = "ClipRewind2.DidRequestAccessibilityPermission"

    static var isGranted: Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestOnceIfNeeded() -> Bool {
        guard !isGranted else { return true }
        guard !UserDefaults.standard.bool(forKey: didRequestKey) else {
            ClipRewind2Diagnostics.log("accessibility.request skipped=already_requested")
            return false
        }

        // Persist before prompting because macOS presents this prompt
        // asynchronously. This prevents a new system prompt on every paste.
        UserDefaults.standard.set(true, forKey: didRequestKey)
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        ClipRewind2Diagnostics.log("accessibility.request prompted=true trustedImmediately=\(trusted)")
        return trusted
    }

    static func retryRequest() {
        guard !isGranted else { return }
        UserDefaults.standard.removeObject(forKey: didRequestKey)
        _ = requestOnceIfNeeded()
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class ClipboardMonitor {
    private let store: HistoryStore
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var ignoredChangeCount: Int?

    init(store: HistoryStore) { self.store = store }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    func poll() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        if ignoredChangeCount == count {
            ignoredChangeCount = nil
            ClipRewind2Diagnostics.log("clipboard.poll ignored_restore count=\(count)")
            return
        }

        // Prefer a real image representation over any text/URL fallback on the same copy.
        if let data = pasteboard.data(forType: .tiff) {
            store.addImage(data)
        } else if let png = pasteboard.data(forType: NSPasteboard.PasteboardType("public.png")) {
            store.addImage(png)
        } else if let image = pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage,
                  let tiff = image.tiffRepresentation {
            store.addImage(tiff)
        } else if let text = pasteboard.string(forType: .string) {
            store.addText(text)
        }
    }

    @discardableResult
    func restore(_ entry: ClipboardEntry) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var restored = false
        switch entry.kind {
        case .text:
            if let text = entry.text { restored = pasteboard.setString(text, forType: .string) }
        case .image:
            if let data = store.imageData(for: entry), let image = NSImage(data: data) { restored = pasteboard.writeObjects([image]) }
        }
        lastChangeCount = pasteboard.changeCount
        ignoredChangeCount = lastChangeCount
        ClipRewind2Diagnostics.log("clipboard.restore entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue) success=\(restored) changeCount=\(lastChangeCount)")
        return restored
    }
}
