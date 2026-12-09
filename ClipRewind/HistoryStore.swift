import AppKit
import Combine
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ClipboardPayload: String, Codable { case text, image, files }

struct ClipboardFileReference: Codable, Equatable {
    var bookmarkData: Data
    var originalPath: String

    var resolvedURL: URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    var displayName: String { resolvedURL?.lastPathComponent ?? URL(fileURLWithPath: originalPath).lastPathComponent }
}

struct ClipboardEntry: Identifiable, Codable, Equatable {
    var id: UUID
    var createdAt: Date
    var kind: ClipboardPayload
    var text: String?
    var imageFilename: String?
    var thumbnailFilename: String?
    var files: [ClipboardFileReference]?
    var contentHash: String?
    var pinned: Bool
}

@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var maxItems: Int
    private let directory: URL
    private let indexURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init() {
        let defaults = UserDefaults.standard
        let savedLimit = (defaults.object(forKey: "ClipRewind2.MaxItems") as? Int)
            ?? (defaults.object(forKey: "ClipRewind2.MaxUnpinnedItems") as? Int)
            ?? 25
        maxItems = min(max(savedLimit, 1), 100)
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ClipRewind2", isDirectory: true)
        indexURL = directory.appendingPathComponent("history.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func load() {
        guard let data = try? Data(contentsOf: indexURL), let decoded = try? decoder.decode([ClipboardEntry].self, from: data) else { return }
        let validEntries = decoded.filter { entry in
            switch entry.kind {
            case .text: return true
            case .image: return imageURL(for: entry).map { FileManager.default.fileExists(atPath: $0.path) } == true
            case .files: return !(entry.files ?? []).isEmpty
            }
        }
        entries = validEntries.filter(\.pinned) + validEntries.filter { !$0.pinned }
        prune()
        save()
    }

    @discardableResult
    func addText(_ text: String) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        let capturedText = UserDefaults.standard.bool(forKey: "ClipRewind2.HideSecrets") ? Self.redactSecrets(in: text) : text
        let hash = digest(Data(capturedText.utf8))
        guard !entries.contains(where: { $0.kind == .text && ($0.contentHash == hash || $0.text == capturedText) }) else { return capturedText }
        entries.insert(ClipboardEntry(id: UUID(), createdAt: Date(), kind: .text, text: capturedText, imageFilename: nil, thumbnailFilename: nil, files: nil, contentHash: hash, pinned: false), at: unpinnedInsertionIndex)
        prune(); save()
        return capturedText
    }

    private static let secretAssignmentExpression = try! NSRegularExpression(
        pattern: #"(?:^|[,{(\s])(?:(?:export|let|var|const)\s+)?(["']?[A-Za-z_$][A-Za-z0-9_.$-]*["']?)\s*(?:=|:)\s*("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^,;#}\]\r\n]+)"#,
        options: [.caseInsensitive]
    )
    private static let camelCaseBoundaryExpression = try! NSRegularExpression(
        pattern: #"(?<=[A-Z])(?=[A-Z][a-z])|(?<=[a-z0-9])(?=[A-Z])|[^A-Za-z0-9]+"#
    )

    private static func redactSecrets(in text: String) -> String {
        let source = text as NSString
        let matches = secretAssignmentExpression.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }

        let redacted = NSMutableString(string: text)
        for match in matches.reversed() where match.numberOfRanges >= 3 {
            let key = source.substring(with: match.range(at: 1))
            guard isSecretField(key) else { continue }
            let valueRange = match.range(at: 2)
            let value = source.substring(with: valueRange)
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let trailingWhitespace = String(value.reversed().prefix(while: { $0.isWhitespace }).reversed())
            let placeholder: String
            if trimmed.first == "\"", trimmed.last == "\"" {
                placeholder = "\"[REDACTED]\""
            } else if trimmed.first == "'", trimmed.last == "'" {
                placeholder = "'[REDACTED]'"
            } else {
                placeholder = "[REDACTED]"
            }
            redacted.replaceCharacters(in: valueRange, with: placeholder + trailingWhitespace)
        }
        return redacted as String
    }

    private static func isSecretField(_ rawKey: String) -> Bool {
        let key = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        let words = camelCaseBoundaryExpression.stringByReplacingMatches(
            in: key,
            range: NSRange(location: 0, length: (key as NSString).length),
            withTemplate: " "
        ).lowercased().split(separator: " ")
        let sensitiveWords: Set<String> = ["password", "passwd", "pwd", "token", "tokens", "secret", "secrets", "key", "keys", "credential", "credentials"]
        return words.contains { sensitiveWords.contains(String($0)) }
    }

    func addImage(_ data: Data) {
        guard let image = NSImage(data: data), let tiff = image.tiffRepresentation else { return }
        let hash = digest(tiff)
        guard !entries.contains(where: { $0.kind == .image && $0.contentHash == hash }) else { return }
        let id = UUID().uuidString
        let name = "\(id).tiff"
        let thumbnailName = "\(id)-thumb.jpg"
        do {
            try tiff.write(to: directory.appendingPathComponent(name), options: .atomic)
            let thumbnailURL = directory.appendingPathComponent(thumbnailName)
            var savedThumbnailName: String?
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480,
                    kCGImageSourceCreateThumbnailWithTransform: true
               ] as CFDictionary),
               let destination = CGImageDestinationCreateWithURL(thumbnailURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
                if CGImageDestinationFinalize(destination) {
                    savedThumbnailName = thumbnailName
                } else {
                    try? FileManager.default.removeItem(at: thumbnailURL)
                }
            }
            if savedThumbnailName == nil { ClipRewindDiagnostics.log("image.thumbnail failed sourceBytes=\(data.count)") }
            entries.insert(ClipboardEntry(id: UUID(), createdAt: Date(), kind: .image, text: nil, imageFilename: name, thumbnailFilename: savedThumbnailName, files: nil, contentHash: hash, pinned: false), at: unpinnedInsertionIndex)
        } catch { return }
        prune(); save()
    }

    func addFiles(_ urls: [URL]) {
        let files = urls.compactMap { url -> ClipboardFileReference? in
            guard url.isFileURL, let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return nil }
            return ClipboardFileReference(bookmarkData: data, originalPath: url.path)
        }
        guard !files.isEmpty else { return }
        let paths = Set(files.map { URL(fileURLWithPath: $0.originalPath).standardizedFileURL.path })
        if let duplicateIndex = entries.firstIndex(where: { existing in
            guard existing.kind == .files, let existingFiles = existing.files else { return false }
            let existingPaths = Set(existingFiles.map {
                ($0.resolvedURL ?? URL(fileURLWithPath: $0.originalPath)).standardizedFileURL.path
            })
            return existingPaths == paths
        }) {
            // Keep the existing history row, but refresh its bookmarks from this
            // copy so a stale file reference does not break later paste or drag.
            entries[duplicateIndex].files = files
            save()
            return
        }
        entries.insert(ClipboardEntry(id: UUID(), createdAt: Date(), kind: .files, text: nil, imageFilename: nil, thumbnailFilename: nil, files: files, contentHash: nil, pinned: false), at: unpinnedInsertionIndex)
        prune(); save()
    }

    func fileURLs(for entry: ClipboardEntry) -> [URL] {
        (entry.files ?? []).compactMap { file in
            if let resolved = file.resolvedURL, FileManager.default.fileExists(atPath: resolved.path) { return resolved }
            let original = URL(fileURLWithPath: file.originalPath)
            return FileManager.default.fileExists(atPath: original.path) ? original : nil
        }
    }

    func mediaPreviewURL(for entry: ClipboardEntry, at index: Int) -> URL? {
        guard let url = fileURLs(for: entry).dropFirst(index).first,
              let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
        return url
    }

    func fileIcon(for entry: ClipboardEntry, at index: Int) -> NSImage? {
        guard let file = entry.files?.dropFirst(index).first else { return nil }
        let url = file.resolvedURL ?? URL(fileURLWithPath: file.originalPath)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return NSWorkspace.shared.icon(for: UTType.folder)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    func imageURL(for entry: ClipboardEntry) -> URL? { entry.imageFilename.map { directory.appendingPathComponent($0) } }
    func thumbnailURL(for entry: ClipboardEntry) -> URL? { entry.thumbnailFilename.map { directory.appendingPathComponent($0) } }
    func imageData(for entry: ClipboardEntry) -> Data? { imageURL(for: entry).flatMap { try? Data(contentsOf: $0) } }
    func previewImage(for entry: ClipboardEntry) -> NSImage? {
        if let thumbnailURL = thumbnailURL(for: entry), let thumbnail = NSImage(contentsOf: thumbnailURL) {
            return thumbnail
        }
        return imageData(for: entry).flatMap(NSImage.init(data:))
    }

    func togglePin(_ entry: ClipboardEntry) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        var updated = entries.remove(at: i)
        updated.pinned.toggle()
        let pinnedCount = entries.prefix(while: \.pinned).count
        entries.insert(updated, at: pinnedCount)
        prune(); save()
    }

    func moveEntry(_ id: UUID, to destinationID: UUID, after: Bool) {
        guard id != destinationID,
              let source = entries.first(where: { $0.id == id }),
              let destination = entries.first(where: { $0.id == destinationID }),
              source.pinned == destination.pinned else { return }

        let groupPositions = entries.indices.filter { entries[$0].pinned == source.pinned }
        var group = groupPositions.map { entries[$0] }
        guard let sourceIndex = group.firstIndex(where: { $0.id == id }) else { return }
        let movedEntry = group.remove(at: sourceIndex)
        guard let destinationIndex = group.firstIndex(where: { $0.id == destinationID }) else { return }
        group.insert(movedEntry, at: destinationIndex + (after ? 1 : 0))
        for (position, entry) in zip(groupPositions, group) { entries[position] = entry }
        save()
    }

    func delete(_ entry: ClipboardEntry) {
        entries.removeAll { $0.id == entry.id }
        removeImage(for: entry); save()
    }

    func clearUnpinned() {
        let removed = entries.filter { !$0.pinned }
        removed.forEach(removeImage)
        entries.removeAll { !$0.pinned }; save()
    }

    func setMaxItems(_ count: Int) {
        let updatedCount = min(max(count, 1), 100)
        guard updatedCount != maxItems else { return }
        maxItems = updatedCount
        UserDefaults.standard.set(updatedCount, forKey: "ClipRewind2.MaxItems")
        prune()
        save()
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(entries)
            try data.write(to: indexURL, options: .atomic)
        } catch { NSLog("ClipRewind could not save history: %@", error.localizedDescription) }
    }

    private func prune() {
        let pinnedCount = entries.filter(\.pinned).count
        let unpinnedToKeep = max(0, maxItems - pinnedCount)
        let unpinned = entries.filter { !$0.pinned }
        let evicted = Set(unpinned.dropFirst(unpinnedToKeep).map(\.id))
        let removed = entries.filter { evicted.contains($0.id) }
        removed.forEach(removeImage)
        entries.removeAll { evicted.contains($0.id) }
    }
    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private var unpinnedInsertionIndex: Int { entries.prefix(while: \.pinned).count }
    private func removeImage(for entry: ClipboardEntry) {
        if let url = imageURL(for: entry) { try? FileManager.default.removeItem(at: url) }
        if let url = thumbnailURL(for: entry) { try? FileManager.default.removeItem(at: url) }
    }
}
