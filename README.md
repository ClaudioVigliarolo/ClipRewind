# ClipRewind

<img src="assets/cliprewind-icon.png" width="128" alt="ClipRewind app icon">

**Win+V-style clipboard history for macOS.** Copy text or an image, open ClipRewind, and paste an earlier item back where you were working.

**Download for Mac:** [GitHub Releases](https://github.com/ClaudioVigliarolo/ClipRewind/releases) (the app download will appear with the first release) · **Demo:** coming soon

## Requirements

- Apple Silicon Mac (arm64)
- macOS 14 or later is the current deployment target. The oldest macOS version verified at runtime will be listed here before the first public release.

## Install and paste

1. Download the ZIP from [GitHub Releases](https://github.com/ClaudioVigliarolo/ClipRewind/releases), unzip it, and move `ClipRewind.app` to Applications.
2. Open ClipRewind from the menu bar. The default shortcut is **⌃R**; **⌥⌘V** and a custom shortcut are available in Settings.
3. To paste automatically, enable ClipRewind under **System Settings → Privacy & Security → Accessibility**. Without that permission, selecting an item puts it on the clipboard so you can press **⌘V** yourself.

## Features

- Clipboard history for plain text and images, including screenshots copied to the clipboard.
- Optional import of screenshot files from the configured macOS Screenshot save location while ClipRewind is running.
- Optional tracking of copied files and folders. A copied selection appears as one history item and can be pasted or dragged out.
- Pin and delete actions, keyboard navigation, and a two-second hover preview for long text and file paths.
- Optional **Hide secrets** setting. When enabled, matching values assigned to common password, token, key, secret, and credential fields are replaced with `[REDACTED]` on the clipboard and in new history items. Standalone values are left unchanged. This is pattern-based and may not recognize every secret format.
- History is stored locally in `~/Library/Application Support/ClipRewind2/`. Clipboard text is not written to the diagnostics log.

## Build from source

1. Open `ClipRewind.xcodeproj` in Xcode.
2. Select the **ClipRewind** scheme and your Mac as the run destination.
3. Choose **Product → Run**.

The project is configured for Apple Silicon, macOS 14.0+, version **0.1.0**, build **1**. See [RELEASING.md](RELEASING.md) for the signing, notarization, packaging, versioning, and first-release checklist.

## Demo

Video demo coming soon.
