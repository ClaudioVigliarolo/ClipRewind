# ClipRewind

<img src="assets/cliprewind-icon.png" width="128" alt="ClipRewind app icon">

**Win+V-style clipboard history for macOS.** Copy text or an image, open ClipRewind, and paste an earlier item back where you were working.

**Download for Mac:** [GitHub Releases](https://github.com/ClaudioVigliarolo/ClipRewind/releases) (the app download will appear with the first release) · **Demo:** coming soon

## Requirements

- Apple Silicon Mac (arm64)
- macOS 14 or later is the current deployment target. The oldest macOS version verified at runtime will be listed here before the first public release.

## Install and paste

1. Download the ZIP from [GitHub Releases](https://github.com/ClaudioVigliarolo/ClipRewind/releases), unzip it, and move `ClipRewind.app` to Applications.
2. Open ClipRewind from the menu bar. The default shortcut is **⌃V**; **⌥⌘V** and a custom shortcut are available in Settings.
3. To paste automatically, enable ClipRewind under **System Settings → Privacy & Security → Accessibility**. Without that permission, selecting an item puts it on the clipboard so you can press **⌘V** yourself.

## Features

- ⌨️ **Open and paste with your keyboard** — bring up history with a shortcut, move between clips with the arrow keys, and press Return to paste. Choose a shortcut preset or record your own. Automatic paste uses Accessibility access; without it, the selected clip is ready for ⌘V.
- 📝 **Keep text and images handy** — revisit copied text, images, and screenshots without switching back to the app you copied them from. Screenshot files saved in macOS’s screenshot folder are also picked up while ClipRewind is running.
- 📂 **Bring back entire file selections** — optionally track copied files and folders from Finder. A multi-file or folder selection stays together as one history item, ready to paste or drag out later.
- 🖱️ **Drag clips straight into your work** — drag text, images, files, or folders from history into another app or Finder.
- ↕️ **Arrange the clips you care about** — drag items into your preferred order, pin important clips to the top, and delete items you no longer need.
- 🔒 **Hide secrets before they get pasted** — optionally replace values assigned to common password, token, key, secret, and credential fields with `[REDACTED]` on the clipboard and in new history clips. Standalone values are left unchanged. Detection is pattern-based and may not catch every format.
- 👀 **Preview before you paste** — hover for two seconds to see long text or the names and full paths of copied files and folders.
- 🧹 **Keep history tidy** — repeated copies of the same item don’t create duplicate entries. Set a history limit and clear unpinned clips while keeping saved pins.
- 🏠 **Your history stays on your Mac** — clips are stored locally in `~/Library/Application Support/ClipRewind2/`, and clipboard text isn’t written to the diagnostics log.

## Build from source

1. Open `ClipRewind.xcodeproj` in Xcode.
2. Select the **ClipRewind** scheme and your Mac as the run destination.
3. Choose **Product → Run**.

The project is configured for Apple Silicon, macOS 14.0+, version **0.1.0**, build **1**. See [RELEASING.md](RELEASING.md) for the signing, notarization, packaging, versioning, and first-release checklist.

## Demo

Video demo coming soon.
