import AppKit
import SwiftUI
import ApplicationServices
import Carbon

private final class HistoryPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        super.sendEvent(event)
    }
}

private struct PanelDragSnapshot {
    let panelOrigin: NSPoint
    let cursorOrigin: NSPoint
}

@MainActor
final class HistoryPanelController: NSObject {
    private let store: HistoryStore
    private let monitor: ClipboardMonitor
    private let keyboardState: PanelKeyboardState
    private var panel: HistoryPanel!
    private var previousApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var workspaceObserver: NSObjectProtocol?

    init(store: HistoryStore, monitor: ClipboardMonitor) {
        self.store = store
        self.monitor = monitor
        keyboardState = PanelKeyboardState(store: store)
        super.init()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  application.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            Task { @MainActor in self?.lastExternalApp = application }
        }
        keyboardState.onPaste = { [weak self] entry in self?.paste(entry) }
        keyboardState.onDismiss = { [weak self] in self?.dismiss() }
        let view = HistoryPanelView(
            store: store,
            keyboardState: keyboardState,
            onPaste: { [weak self] entry in self?.paste(entry) },
            onDismiss: { [weak self] in self?.dismiss() },
            onDragStart: { [weak self] in
                PanelDragSnapshot(panelOrigin: self?.panel.frame.origin ?? .zero, cursorOrigin: NSEvent.mouseLocation)
            },
            onDrag: { [weak self] snapshot in
                let cursor = NSEvent.mouseLocation
                self?.panel.setFrameOrigin(NSPoint(
                    x: snapshot.panelOrigin.x + cursor.x - snapshot.cursorOrigin.x,
                    y: snapshot.panelOrigin.y + cursor.y - snapshot.cursorOrigin.y
                ))
            }
        )
        panel = HistoryPanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: 540), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.onKeyDown = { [weak self] event in self?.keyboardState.handle(event) ?? false }
        panel.contentView = NSHostingView(rootView: view)
    }

    func toggle() {
        guard panel.isVisible else { show(); return }
        if keyboardState.showingSettings {
            keyboardState.showingSettings = false
            keyboardState.resetSelection()
        } else {
            dismiss()
        }
    }
    func show() {
        rememberTargetApplication()
        keyboardState.showingSettings = false
        keyboardState.resetSelection()
        presentPanel()
    }

    func showSettings() {
        if !panel.isVisible { rememberTargetApplication() }
        keyboardState.showingSettings = true
        presentPanel()
    }

    private func presentPanel() {
        panel.setFrameOrigin(preferredPanelOrigin())
        ClipRewind2Diagnostics.log("panel.present target=\(previousApp?.bundleIdentifier ?? "none") accessibility=\(AXIsProcessTrusted())")
        // Match ClipRewind3: show the nonactivating panel without activating the
        // utility app, so the remembered target app remains the positioning context.
        panel.makeKeyAndOrderFront(nil)
    }
    func dismiss() {
        panel.orderOut(nil)
        previousApp = nil
        keyboardState.showingSettings = false
    }

    private func rememberTargetApplication() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = frontmost
        }
        previousApp = lastExternalApp
        ClipRewind2Diagnostics.log("target.capture bundle=\(previousApp?.bundleIdentifier ?? "none") pid=\(previousApp?.processIdentifier ?? 0) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
    }

    private func preferredPanelOrigin() -> NSPoint {
        if let caret = caretBounds(for: previousApp),
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(caret) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            let margin: CGFloat = 12
            let width = panel.frame.width
            let height = panel.frame.height
            let candidates = [
                NSPoint(x: caret.maxX + margin, y: caret.minY - margin - height), // below and right
                NSPoint(x: caret.maxX + margin, y: caret.maxY + margin),           // above and right
                NSPoint(x: caret.minX - margin - width, y: caret.minY - margin - height), // below and left
                NSPoint(x: caret.minX - margin - width, y: caret.maxY + margin)    // above and left
            ]
            if let fitted = candidates.first(where: { origin($0, fitsIn: visible, width: width, height: height) }) {
                return fitted
            }
            return clamp(candidates[0], to: visible, width: width, height: height)
        }

        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return .zero }
        let margin: CGFloat = 14
        let belowPointer = NSPoint(x: pointer.x + margin, y: pointer.y - margin - panel.frame.height)
        if origin(belowPointer, fitsIn: visible, width: panel.frame.width, height: panel.frame.height) {
            return belowPointer
        }
        return clamp(NSPoint(x: pointer.x + margin, y: pointer.y + margin), to: visible, width: panel.frame.width, height: panel.frame.height)
    }

    private func caretBounds(for application: NSRunningApplication?) -> CGRect? {
        guard AXIsProcessTrusted(), let application else { return nil }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
              let focusedValue else { return nil }
        let focusedElement = focusedValue as! AXUIElement

        var rangeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
           let rangeValue {
            var selectedRange = CFRange()
            if AXValueGetValue(rangeValue as! AXValue, .cfRange, &selectedRange), selectedRange.location >= 0 {
                let caretIndex = selectedRange.location + selectedRange.length
                let zeroLengthRange = CFRange(location: caretIndex, length: 0)
                if let bounds = bounds(for: zeroLengthRange, in: focusedElement), bounds.height > 0, bounds.width > 0 {
                    return convertAXRectToAppKit(bounds)
                }

                // Some controls return no bounds for a zero-length caret range.
                if caretIndex > 0 {
                    let precedingCharacter = CFRange(location: caretIndex - 1, length: 1)
                    if let characterBounds = bounds(for: precedingCharacter, in: focusedElement) {
                        let caretRect = CGRect(x: characterBounds.maxX, y: characterBounds.minY, width: 1, height: characterBounds.height)
                        return convertAXRectToAppKit(caretRect)
                    }
                }
            }
        }

        // Empty fields and controls that do not expose text ranges still provide
        // focused-element bounds; anchor the panel beside that input instead of
        // falling all the way back to the mouse pointer.
        return frame(of: focusedElement).map(convertAXRectToAppKit)
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func bounds(for range: CFRange, in element: AXUIElement) -> CGRect? {
        var requestedRange = range
        guard let parameter = AXValueCreate(.cfRange, &requestedRange) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &result) == .success,
              let result else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(result as! AXValue, .cgRect, &rect), !rect.isNull, !rect.isEmpty else { return nil }
        return rect
    }

    private func convertAXRectToAppKit(_ rect: CGRect) -> CGRect {
        let primaryScreenHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main)?.frame.maxY ?? 0
        return CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private func origin(_ origin: NSPoint, fitsIn frame: NSRect, width: CGFloat, height: CGFloat) -> Bool {
        origin.x >= frame.minX && origin.y >= frame.minY && origin.x + width <= frame.maxX && origin.y + height <= frame.maxY
    }

    private func clamp(_ origin: NSPoint, to frame: NSRect, width: CGFloat, height: CGFloat) -> NSPoint {
        let maxX = max(frame.minX, frame.maxX - width)
        let maxY = max(frame.minY, frame.maxY - height)
        return NSPoint(x: min(max(origin.x, frame.minX), maxX), y: min(max(origin.y, frame.minY), maxY))
    }

    private func paste(_ entry: ClipboardEntry) {
        ClipRewind2Diagnostics.log("paste.begin entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue)")
        let restored = monitor.restore(entry)
        let target = previousApp
        ClipRewind2Diagnostics.log("paste.restore result=\(restored) target=\(target?.bundleIdentifier ?? "none") accessibility=\(AXIsProcessTrusted())")
        dismiss()
        guard restored else { return }
        guard AccessibilityPermission.isGranted else {
            _ = AccessibilityPermission.requestOnceIfNeeded()
            ClipRewind2Diagnostics.log("paste.skipped reason=accessibility_permission_missing manual_paste_available=true")
            let notice = NSUserNotification()
            notice.title = "Clipboard item ready"
            notice.informativeText = "Accessibility is off. Press Command–V to paste the selected item."
            NSUserNotificationCenter.default.deliver(notice)
            return
        }
        let activationResult = target?.activate(options: []) ?? false
        ClipRewind2Diagnostics.log("paste.activate result=\(activationResult) targetActive=\(target?.isActive ?? false)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            let source = CGEventSource(stateID: .hidSystemState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            ClipRewind2Diagnostics.log("paste.event created=\(down != nil && up != nil) targetActive=\(target?.isActive ?? false) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
            ClipRewind2Diagnostics.log("paste.event posted=true")
        }
    }

}

@MainActor
private final class PanelKeyboardState: ObservableObject {
    @Published private(set) var selectedID: UUID?
    @Published var showingSettings = false
    private let store: HistoryStore
    var onPaste: ((ClipboardEntry) -> Void)?
    var onDismiss: (() -> Void)?

    init(store: HistoryStore) { self.store = store }

    func resetSelection() { selectedID = store.entries.first?.id }
    func select(_ entry: ClipboardEntry) { selectedID = entry.id }

    func handle(_ event: NSEvent) -> Bool {
        guard !showingSettings else { return false }
        switch event.keyCode {
        case UInt16(kVK_UpArrow): move(-1)
        case UInt16(kVK_DownArrow): move(1)
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            if let entry = store.entries.first(where: { $0.id == selectedID }) { onPaste?(entry) }
        case UInt16(kVK_Escape): onDismiss?()
        default: return false
        }
        return true
    }

    private func move(_ step: Int) {
        let entries = store.entries
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex(where: { $0.id == selectedID }) ?? 0
        selectedID = entries[min(max(current + step, 0), entries.count - 1)].id
    }
}

private struct HistoryPanelView: View {
    @ObservedObject var store: HistoryStore
    @ObservedObject var keyboardState: PanelKeyboardState
    let onPaste: (ClipboardEntry) -> Void
    let onDismiss: () -> Void
    let onDragStart: () -> PanelDragSnapshot
    let onDrag: (PanelDragSnapshot) -> Void
    @State private var pointerIsOverInteractiveContent = false
    @State private var dragStartDecision: Bool?
    @State private var dragStartOrigin: PanelDragSnapshot?

    var body: some View {
        VStack(spacing: 0) {
            if keyboardState.showingSettings {
                settingsHeader
                ClipboardPreferencesView(manager: .shared, store: store, onInteractiveHover: { pointerIsOverInteractiveContent = $0 })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                historyHeader
                historyContent
                historyFooter
            }
        }
        .frame(width: 390, height: 540)
        .background {
            RoundedRectangle(cornerRadius: 20).fill(.regularMaterial)
        }
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.25), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragStartDecision == nil {
                        dragStartDecision = !pointerIsOverInteractiveContent
                        if dragStartDecision == true { dragStartOrigin = onDragStart() }
                    }
                    if dragStartDecision == true, let dragStartOrigin {
                        onDrag(dragStartOrigin)
                    }
                }
                .onEnded { _ in
                    dragStartDecision = nil
                    dragStartOrigin = nil
                }
        )
        .onChange(of: store.entries) { _, entries in
            if !entries.contains(where: { $0.id == keyboardState.selectedID }) { keyboardState.resetSelection() }
        }
    }

    private var historyHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 34, height: 34).background(LinearGradient(colors: [.indigo, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 1) {
                    Text("ClipRewind2").font(.system(size: 15, weight: .semibold))
                    Text("CLIPBOARD HISTORY").font(.system(size: 9, weight: .bold, design: .rounded)).tracking(1.15).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { keyboardState.showingSettings = true } label: { Image(systemName: "gearshape").font(.system(size: 12, weight: .medium)) }
                .buttonStyle(.plain).help("Settings").onHover { pointerIsOverInteractiveContent = $0 }
            Button(action: store.clearUnpinned) { Image(systemName: "trash").font(.system(size: 12, weight: .medium)) }
                .buttonStyle(.plain).help("Clear Unpinned").onHover { pointerIsOverInteractiveContent = $0 }
            Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).frame(width: 26, height: 26).background(.quaternary, in: Circle()) }
                .buttonStyle(.plain).onHover { pointerIsOverInteractiveContent = $0 }
        }.padding(.horizontal, 17).padding(.top, 16).padding(.bottom, 13)
    }

    private var settingsHeader: some View {
        HStack(spacing: 10) {
            Button { keyboardState.showingSettings = false } label: { Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28) }
                .buttonStyle(.plain).help("Back to Clipboard History").onHover { pointerIsOverInteractiveContent = $0 }
            Text("Settings").font(.system(size: 15, weight: .semibold))
            Spacer()
            Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).frame(width: 26, height: 26).background(.quaternary, in: Circle()) }
                .buttonStyle(.plain).onHover { pointerIsOverInteractiveContent = $0 }
        }.padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
    }

    @ViewBuilder
    private var historyContent: some View {
        if store.entries.isEmpty {
            ContentUnavailableView("Nothing copied yet", systemImage: "doc.on.clipboard", description: Text("Copy text or an image and it will appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(store.entries.enumerated()), id: \.element.id) { _, entry in
                            EntryCard(entry: entry, selected: keyboardState.selectedID == entry.id, store: store, onSelect: { keyboardState.select(entry) }, onPaste: { onPaste(entry) }, onHover: { pointerIsOverInteractiveContent = $0 })
                                .id(entry.id)
                                .onChange(of: keyboardState.selectedID) { _, value in if value == entry.id { proxy.scrollTo(entry.id, anchor: .center) } }
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 4)
                }
            }
        }
    }

    private var historyFooter: some View {
        HStack {
            Text("↑ ↓  Navigate")
            Spacer()
            Text("↵  Paste").foregroundStyle(.secondary)
            Text("esc  Close").foregroundStyle(.tertiary)
        }.font(.system(size: 10, weight: .medium, design: .rounded)).padding(.horizontal, 17).padding(.vertical, 11).background(.ultraThinMaterial)
    }

}

private struct EntryCard: View {
    let entry: ClipboardEntry
    let selected: Bool
    @ObservedObject var store: HistoryStore
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onHover: (Bool) -> Void
    @State private var actionsExpanded = false
    @State private var dragStartIndex: Int?
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                if entry.kind == .image, let url = store.thumbnailURL(for: entry), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 58, height: 52).clipShape(RoundedRectangle(cornerRadius: 9))
                } else {
                    Image(systemName: "text.alignleft").font(.system(size: 15, weight: .medium)).foregroundStyle(.indigo).frame(width: 38, height: 38).background(.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.kind == .image ? "Image" : (entry.text ?? "").replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 12, weight: .medium)).lineLimit(2).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.createdAt.formatted(date: .omitted, time: .shortened)).font(.system(size: 10, weight: .regular, design: .rounded)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
            .offset(x: actionsExpanded ? -5 : 0, y: dragOffset)
            .onTapGesture {
                ClipRewind2Diagnostics.log("ui.item_click entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue)")
                onSelect()
                onPaste()
            }
            .simultaneousGesture(DragGesture(minimumDistance: 5)
                .onChanged { value in
                    guard !actionsExpanded else { return }
                    if dragStartIndex == nil {
                        dragStartIndex = store.entries.filter { $0.pinned == entry.pinned }.firstIndex(where: { $0.id == entry.id })
                    }
                    dragOffset = value.translation.height
                }
                .onEnded { value in
                    withAnimation(.snappy(duration: 0.2)) {
                        ClipRewind2Diagnostics.log("ui.item_drag_end entry=\(entry.id.uuidString) deltaY=\(Int(value.translation.height))")
                        reorder(from: dragStartIndex, by: value.translation.height)
                        dragOffset = 0
                        dragStartIndex = nil
                    }
                }
            )

            if actionsExpanded {
                HStack(spacing: 4) {
                    actionButton(entry.pinned ? "pin.slash" : "pin", help: entry.pinned ? "Unpin" : "Pin") {
                        store.togglePin(entry)
                        withAnimation(.snappy(duration: 0.18)) { actionsExpanded = false }
                    }
                    actionButton("trash", help: "Delete", destructive: true) {
                        store.delete(entry)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                HStack(spacing: 4) {
                    if entry.pinned {
                        actionButton("pin.fill", help: "Unpin", foreground: .indigo) {
                            store.togglePin(entry)
                        }
                        .transition(.opacity)
                    }
                    actionButton("ellipsis", help: "More actions") {
                        withAnimation(.snappy(duration: 0.18)) { actionsExpanded = true }
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .frame(minHeight: 65)
        .background {
            RoundedRectangle(cornerRadius: 13)
                .fill(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.035))
                .overlay {
                    RoundedRectangle(cornerRadius: 13)
                        .strokeBorder(dragStartIndex != nil ? Color.accentColor.opacity(0.8) : (selected ? Color.accentColor.opacity(0.65) : .clear), lineWidth: 1.5)
                }
                .shadow(color: .black.opacity(dragStartIndex != nil ? 0.18 : 0), radius: 8, y: 3)
        }
        .onHover { isHovering in
            onHover(isHovering)
            if !isHovering {
                withAnimation(.snappy(duration: 0.18)) { actionsExpanded = false }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func reorder(from startIndex: Int?, by translation: CGFloat) {
        let group = store.entries.filter { $0.pinned == entry.pinned }
        guard let startIndex,
              let currentIndex = group.firstIndex(where: { $0.id == entry.id }) else { return }
        let desired = min(max(startIndex + Int((translation / 87).rounded()), 0), group.count - 1)
        guard desired != currentIndex else { return }
        let movingDown = desired > currentIndex
        let steps = abs(desired - currentIndex)
        for _ in 0..<steps {
            let currentGroup = store.entries.filter { $0.pinned == entry.pinned }
            guard let index = currentGroup.firstIndex(where: { $0.id == entry.id }) else { return }
            let neighbor = currentGroup[index + (movingDown ? 1 : -1)]
            store.moveEntry(entry.id, to: neighbor.id, after: movingDown)
        }
    }

    private func actionButton(_ symbol: String, help: String, destructive: Bool = false, foreground: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(foreground ?? (destructive ? Color.red : Color.secondary))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

