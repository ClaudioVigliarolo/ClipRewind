import AppKit
import ApplicationServices
import os
import UniformTypeIdentifiers

enum ClipboardImagePasteboardItem {
    static func make(data: Data) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        item.setData(data, forType: .tiff)
        if let bitmap = NSBitmapImageRep(data: data),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            item.setData(pngData, forType: .png)
        }
        return item
    }
}

enum ClipRewindDiagnostics {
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
            ClipRewindDiagnostics.log("accessibility.request skipped=already_requested")
            return false
        }

        // Persist before prompting because macOS presents this prompt
        // asynchronously. This prevents a new system prompt on every paste.
        UserDefaults.standard.set(true, forKey: didRequestKey)
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        ClipRewindDiagnostics.log("accessibility.request prompted=true trustedImmediately=\(trusted)")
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
            ClipRewindDiagnostics.log("clipboard.poll ignored_restore count=\(count)")
            return
        }

        // Finder file copies can also vend image representations (notably for
        // image files). Preserve the file references before considering image
        // representations so selecting the entry pastes the file itself.
        let copiedFiles = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?
            .compactMap { ($0 as? URL)?.standardizedFileURL } ?? []
        if !copiedFiles.isEmpty {
            if UserDefaults.standard.bool(forKey: "ClipRewind2.TrackFiles") {
                store.addFiles(copiedFiles)
            } else {
                ClipRewindDiagnostics.log("clipboard.poll ignored_file_copy count=\(copiedFiles.count) reason=setting_disabled")
            }
        // If a non-file copy contains an image plus text/URL fallback, keep it
        // as a single image entry.
        } else if let data = pasteboard.data(forType: .tiff) {
            store.addImage(data)
        } else if let png = pasteboard.data(forType: NSPasteboard.PasteboardType("public.png")) {
            store.addImage(png)
        } else if let imageData = pasteboard.types?.lazy
            .filter({ UTType($0.rawValue)?.conforms(to: .image) == true })
            .compactMap({ pasteboard.data(forType: $0) })
            .first(where: { NSImage(data: $0) != nil }) {
            store.addImage(imageData)
        } else if let image = pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage,
                  let tiff = image.tiffRepresentation {
            store.addImage(tiff)
        } else if let text = pasteboard.string(forType: .string) {
            let capturedText = store.addText(text)
            if capturedText != text {
                pasteboard.clearContents()
                pasteboard.setString(capturedText, forType: .string)
                lastChangeCount = pasteboard.changeCount
                ignoredChangeCount = lastChangeCount
                ClipRewindDiagnostics.log("clipboard.redacted count=\(lastChangeCount)")
            }
        }
    }

    @discardableResult
    func restore(_ entry: ClipboardEntry) -> Bool {
        let pasteboard = NSPasteboard.general
        let fileURLs = entry.kind == .files ? store.fileURLs(for: entry) : []
        // Resolve first; a stale file reference must not erase the user's
        // current clipboard contents.
        if entry.kind == .files, fileURLs.isEmpty { return false }
        pasteboard.clearContents()
        var restored = false
        switch entry.kind {
        case .text:
            if let text = entry.text { restored = pasteboard.setString(text, forType: .string) }
        case .image:
            if let data = store.imageData(for: entry), NSImage(data: data) != nil,
               let imageItem = ClipboardImagePasteboardItem.make(data: data) {
                restored = pasteboard.writeObjects([imageItem])
                ClipRewindDiagnostics.log("clipboard.restore image_representations tiff=true png=\(imageItem.data(forType: .png) != nil)")
            }
        case .files:
            restored = pasteboard.writeObjects(fileURLs as [NSURL])
            ClipRewindDiagnostics.log("clipboard.restore file_urls count=\(fileURLs.count) pathsExist=\(fileURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })")
        }
        lastChangeCount = pasteboard.changeCount
        ignoredChangeCount = lastChangeCount
        ClipRewindDiagnostics.log("clipboard.restore entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue) success=\(restored) changeCount=\(lastChangeCount)")
        return restored
    }
}

/// Imports screenshot files saved by macOS Screenshot into the same local
/// image history used for images copied to the clipboard.
@MainActor
final class ScreenshotFileMonitor {
    private struct PendingFile {
        var size: Int
        var unchangedScans: Int
    }

    private let store: HistoryStore
    private var directory: URL
    private var timer: Timer?
    private var seenPaths = Set<String>()
    private var pendingFiles: [String: PendingFile] = [:]

    init(store: HistoryStore) {
        self.store = store
        directory = Self.currentScreenshotDirectory()
    }

    func start() {
        guard timer == nil else { return }
        // Existing screenshots are not history copies. Only capture files created
        // after monitoring begins.
        for url in screenshotFiles(in: directory) { seenPaths.insert(url.path) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    private func scan() {
        let currentDirectory = Self.currentScreenshotDirectory()
        if currentDirectory.path != directory.path {
            directory = currentDirectory
            pendingFiles.removeAll()
            for url in screenshotFiles(in: directory) { seenPaths.insert(url.path) }
        }
        for url in screenshotFiles(in: directory) {
            guard !seenPaths.contains(url.path),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize,
                  size > 0 else { continue }
            if var pending = pendingFiles[url.path] {
                if pending.size == size {
                    pending.unchangedScans += 1
                } else {
                    pending.size = size
                    pending.unchangedScans = 0
                }
                pendingFiles[url.path] = pending
                guard pending.unchangedScans >= 1 else { continue }
                guard let data = try? Data(contentsOf: url), NSImage(data: data) != nil else { continue }
                store.addImage(data)
                seenPaths.insert(url.path)
                pendingFiles.removeValue(forKey: url.path)
            } else {
                pendingFiles[url.path] = PendingFile(size: size, unchangedScans: 0)
            }
        }
    }

    private func screenshotFiles(in directory: URL) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let imageExtensions: Set<String> = ["png", "heic", "heif", "jpg", "jpeg", "tif", "tiff"]
        let screenshotPrefixes = ["screenshot", "screen shot", "schermata", "captura de pantalla", "bildschirmfoto", "capture d’écran", "capture d'ecran", "captura de ecrã"]
        return urls.filter { url in
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return imageExtensions.contains(url.pathExtension.lowercased())
                && screenshotPrefixes.contains(where: name.hasPrefix)
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private static func currentScreenshotDirectory() -> URL {
        let configuredLocation = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        if let configuredLocation, !configuredLocation.isEmpty {
            return URL(fileURLWithPath: (configuredLocation as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }
}
