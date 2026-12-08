import AppKit
import Foundation
import SwiftUI

private struct ClipRewindIconArtwork: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.31, green: 0.27, blue: 0.90),
                    Color(red: 0.00, green: 0.72, blue: 0.82)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 560, weight: .regular))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.20), radius: 22, x: 0, y: -7)
        }
        .frame(width: 1024, height: 1024)
    }
}

@MainActor
private func generateIconSet() throws {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let iconSet = repositoryRoot
        .appendingPathComponent("ClipRewind/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
    let temporaryMaster = FileManager.default.temporaryDirectory.appendingPathComponent("ClipRewind-AppIcon-1024.png")

    try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)

    let renderer = ImageRenderer(content: ClipRewindIconArtwork())
    renderer.scale = 1
    renderer.isOpaque = true
    guard let cgImage = renderer.cgImage else {
        fatalError("Could not render the app icon artwork.")
    }
    let bitmap = NSBitmapImageRep(cgImage: cgImage)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("Could not encode the app icon as PNG.")
    }
    try png.write(to: temporaryMaster, options: .atomic)

    let iconSizes: [(name: String, pixels: Int)] = [
        ("AppIcon-16.png", 16),
        ("AppIcon-32.png", 32),
        ("AppIcon-32@2x.png", 64),
        ("AppIcon-128.png", 128),
        ("AppIcon-128@2x.png", 256),
        ("AppIcon-256.png", 256),
        ("AppIcon-256@2x.png", 512),
        ("AppIcon-512.png", 512),
        ("AppIcon-512@2x.png", 1024)
    ]

    for icon in iconSizes {
        let output = iconSet.appendingPathComponent(icon.name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["-z", String(icon.pixels), String(icon.pixels), temporaryMaster.path, "-o", output.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            fatalError("Could not generate \(icon.name).")
        }
    }

    let contents = #"""
    {
      "images" : [
        { "filename" : "AppIcon-16.png", "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
        { "filename" : "AppIcon-32.png", "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
        { "filename" : "AppIcon-32.png", "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
        { "filename" : "AppIcon-32@2x.png", "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
        { "filename" : "AppIcon-128.png", "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
        { "filename" : "AppIcon-128@2x.png", "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
        { "filename" : "AppIcon-256.png", "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
        { "filename" : "AppIcon-256@2x.png", "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
        { "filename" : "AppIcon-512.png", "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
        { "filename" : "AppIcon-512@2x.png", "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
      ],
      "info" : { "author" : "xcode", "version" : 1 }
    }
    """#
    try Data(contents.utf8).write(to: iconSet.appendingPathComponent("Contents.json"), options: .atomic)
    try? FileManager.default.removeItem(at: temporaryMaster)
    print("Generated AppIcon asset set at \(iconSet.path)")
}

@main
private struct GenerateClipRewindIcon {
    @MainActor
    static func main() throws {
        try generateIconSet()
    }
}
