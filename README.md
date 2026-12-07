# ClipRewind

ClipRewind is a native macOS menu bar clipboard history for Apple Silicon. It keeps recent plain text and images locally, supports pins, and restores a selected item to the app you were using.

## Requirements

- macOS 14 or later
- Apple Silicon (arm64)
- Xcode 15 or later

## Build and run

1. Open `ClipRewind.xcodeproj` in Xcode.
2. Select the **ClipRewind** scheme and your Mac as the run destination.
3. Choose **Product → Run**.
4. Open history with **⌃R** by default, **⌥⌘V** as the alternate preset, or a custom shortcut. If the shortcut is already taken by another app, use the menu bar fallback.
5. For automatic paste, enable **ClipRewind** in **System Settings → Privacy & Security → Accessibility**. Without permission, selecting an item restores it to the clipboard so you can paste manually with **⌘V**.
6. **Open ClipRewind at startup** is enabled by default in Settings. macOS may ask you to approve it under **System Settings → General → Login Items**.

History continues to use `~/Library/Application Support/ClipRewind2/` so existing entries are preserved after renaming. The latest 25 unpinned entries are kept; pinned entries remain until unpinned or deleted. Images retain their full payload for paste and use a smaller thumbnail in the panel. Image entries, including screenshots, can be pinned like text entries. Images copied to the clipboard are captured automatically; screenshot image files saved by macOS are imported from the configured Screenshot save location while ClipRewind is running. Existing files in that folder are not imported. **Track copied files and folders** is off by default; when enabled, Finder copies are saved as grouped file references with Finder icons and filenames, and restored as file URLs. If a referenced file is deleted or becomes inaccessible, it cannot be pasted. Clipboard content is not logged. Emoji, GIFs, and symbols are outside this first version.

## Use

Copy text or an image in any app, open the panel, move through the mixed list with **↑/↓**, and press **Return** or click an item to paste it. Hover over text or file entries for three seconds to preview up to 500 words or the full path. Press **Escape** to dismiss. Each card has pin/unpin and delete actions; the header can clear all unpinned entries.
