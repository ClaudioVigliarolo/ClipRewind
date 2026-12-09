import AppKit
import SwiftUI
import ApplicationServices
import Carbon
import QuickLookThumbnailing

private final class HistoryPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?
    var onActivity: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown || event.type == .leftMouseDown || event.type == .rightMouseDown { onActivity?() }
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
    private var previousFocusedElement: AXUIElement?
    private var previousFocusedRole: String?
    private var lastExternalApp: NSRunningApplication?
    private var lastExternalFocusedElement: AXUIElement?
    private var lastExternalFocusedRole: String?
    private var workspaceObserver: NSObjectProtocol?
    private var idleCloseTask: Task<Void, Never>?
    private var pointerIsInsidePanel = false
    private var fadeGeneration = 0

    init(store: HistoryStore, monitor: ClipboardMonitor) {
        self.store = store
        self.monitor = monitor
        UserDefaults.standard.register(defaults: [
            "ClipRewind2.AutoCloseSeconds": 0,
            "ClipRewind2.FadeOutSeconds": 2,
            "ClipRewind2.CloseOnPaste": true
        ])
        keyboardState = PanelKeyboardState(store: store)
        super.init()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  application.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            Task { @MainActor in
                guard let self else { return }
                self.lastExternalApp = application
                self.lastExternalFocusedElement = self.focusedElement(for: application)
                self.lastExternalFocusedRole = self.accessibilityRole(of: self.lastExternalFocusedElement)
                ClipRewindDiagnostics.log("target.refresh bundle=\(application.bundleIdentifier ?? "none") pid=\(application.processIdentifier) focusRole=\(self.lastExternalFocusedRole ?? "unknown")")
            }
        }
        keyboardState.onPaste = { [weak self] entry in self?.paste(entry) }
        keyboardState.onDismiss = { [weak self] in self?.dismiss() }
        let view = HistoryPanelView(
            store: store,
            keyboardState: keyboardState,
            onPaste: { [weak self] entry in self?.paste(entry) },
            onDismiss: { [weak self] in self?.dismiss() },
            onPanelHover: { [weak self] in self?.setPointerInsidePanel($0) },
            onActivity: { [weak self] in self?.resetIdleCloseTimer() },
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
        panel.onActivity = { [weak self] in self?.resetIdleCloseTimer() }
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
        panel.alphaValue = 1
        pointerIsInsidePanel = panel.frame.contains(NSEvent.mouseLocation)
        ClipRewindDiagnostics.log("panel.present target=\(previousApp?.bundleIdentifier ?? "none") accessibility=\(AXIsProcessTrusted())")
        // Match ClipRewind3: show the nonactivating panel without activating the
        // utility app, so the remembered target app remains the positioning context.
        panel.makeKeyAndOrderFront(nil)
        let target = previousApp
        let initialOrigin = panel.frame.origin
        for delay in [0.12, 0.32] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak target] in
                guard let self, let target, self.panel.isVisible,
                      self.previousApp?.processIdentifier == target.processIdentifier,
                      self.panel.frame.origin == initialOrigin,
                      let caret = self.caretBounds(for: target),
                      let caretOrigin = self.panelOrigin(forCaret: caret) else { return }
                self.panel.setFrameOrigin(caretOrigin)
                ClipRewindDiagnostics.log("panel.position refreshed source=focused_input x=\(Int(caretOrigin.x)) y=\(Int(caretOrigin.y))")
            }
        }
        resetIdleCloseTimer()
    }
    func dismiss() {
        idleCloseTask?.cancel()
        idleCloseTask = nil
        fadeGeneration += 1
        panel.alphaValue = 1
        panel.orderOut(nil)
        previousApp = nil
        previousFocusedElement = nil
        previousFocusedRole = nil
        keyboardState.showingSettings = false
    }

    private func setPointerInsidePanel(_ inside: Bool) {
        pointerIsInsidePanel = inside
        if inside {
            idleCloseTask?.cancel()
            idleCloseTask = nil
            cancelFade()
        } else {
            resetIdleCloseTimer()
        }
    }

    private func resetIdleCloseTimer() {
        idleCloseTask?.cancel()
        idleCloseTask = nil
        guard panel.isVisible, !pointerIsInsidePanel else { return }
        let timeout = UserDefaults.standard.integer(forKey: "ClipRewind2.AutoCloseSeconds")
        guard timeout > 0 else { cancelFade(); return }
        cancelFade()
        idleCloseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.beginFadeOut()
        }
    }

    private func cancelFade() {
        fadeGeneration += 1
        panel.alphaValue = 1
    }

    private func beginFadeOut() {
        guard panel.isVisible, !pointerIsInsidePanel else { return }
        let fadeSeconds = UserDefaults.standard.integer(forKey: "ClipRewind2.FadeOutSeconds")
        guard fadeSeconds > 0 else { dismiss(); return }
        fadeGeneration += 1
        let generation = fadeGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = TimeInterval(fadeSeconds)
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.fadeGeneration == generation, !self.pointerIsInsidePanel else { return }
                self.dismiss()
            }
        }
    }

    private func rememberTargetApplication() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = frontmost
        }
        previousApp = lastExternalApp
        previousFocusedElement = focusedElement(for: previousApp)
        previousFocusedRole = accessibilityRole(of: previousFocusedElement)
        lastExternalFocusedElement = previousFocusedElement
        lastExternalFocusedRole = previousFocusedRole
        ClipRewindDiagnostics.log("target.capture bundle=\(previousApp?.bundleIdentifier ?? "none") pid=\(previousApp?.processIdentifier ?? 0) focusRole=\(previousFocusedRole ?? "unknown") frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
    }

    private func focusedElement(for application: NSRunningApplication?) -> AXUIElement? {
        guard AXIsProcessTrusted(), let application else { return nil }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value else { return nil }
        return (value as! AXUIElement)
    }

    private func accessibilityRole(of element: AXUIElement?) -> String? {
        guard let element else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func preferredPanelOrigin() -> NSPoint {
        if let caret = caretBounds(for: previousApp) {
            if let origin = panelOrigin(forCaret: caret) { return origin }
        }

        // Without Accessibility, the caret cannot be queried. Keep the existing
        // pointer-based fallback and record that it was used for diagnosis.
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return .zero }
        let margin: CGFloat = 14
        let width = panel.frame.width
        let height = panel.frame.height
        let candidates: [(name: String, origin: NSPoint)] = [
            ("below-right", NSPoint(x: pointer.x + margin, y: pointer.y - margin - height)),
            ("below-left", NSPoint(x: pointer.x - margin - width, y: pointer.y - margin - height)),
            ("above-right", NSPoint(x: pointer.x + margin, y: pointer.y + margin)),
            ("above-left", NSPoint(x: pointer.x - margin - width, y: pointer.y + margin))
        ]
        let chosen = candidates.first(where: { origin($0.origin, fitsIn: visible, width: width, height: height) })
            ?? candidates
                .map { (name: $0.name, origin: clamp($0.origin, to: visible, width: width, height: height)) }
                .min { lhs, rhs in
                    overlapArea(at: lhs.origin, with: CGRect(x: pointer.x - margin, y: pointer.y - margin, width: margin * 2, height: margin * 2), width: width, height: height)
                        < overlapArea(at: rhs.origin, with: CGRect(x: pointer.x - margin, y: pointer.y - margin, width: margin * 2, height: margin * 2), width: width, height: height)
                } ?? (name: "clamped", origin: clamp(candidates[0].origin, to: visible, width: width, height: height))
        let chosenOrigin = chosen.origin
        ClipRewindDiagnostics.log("panel.position source=pointer placement=\(chosen.name) accessibility=\(AXIsProcessTrusted()) x=\(Int(chosenOrigin.x)) y=\(Int(chosenOrigin.y))")
        return chosenOrigin
    }

    private func panelOrigin(forCaret caret: CGRect) -> NSPoint? {
        let caretCenter = NSPoint(x: caret.midX, y: caret.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(caretCenter) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(caret) })
            ?? NSScreen.main
        guard let screen else { return nil }
        let visible = screen.visibleFrame
        let margin: CGFloat = 12
        let width = panel.frame.width
        let height = panel.frame.height
        let candidates: [(name: String, origin: NSPoint)] = [
            ("after-caret-below-right", NSPoint(x: caret.maxX + margin, y: caret.minY - margin - height)),
            ("after-caret-above-right", NSPoint(x: caret.maxX + margin, y: caret.maxY + margin)),
            ("before-caret-below-left", NSPoint(x: caret.minX - margin - width, y: caret.minY - margin - height)),
            ("before-caret-above-left", NSPoint(x: caret.minX - margin - width, y: caret.maxY + margin))
        ]

        if let fitted = candidates.first(where: { origin($0.origin, fitsIn: visible, width: width, height: height) }) {
            ClipRewindDiagnostics.log("panel.position source=caret placement=\(fitted.name) x=\(Int(fitted.origin.x)) y=\(Int(fitted.origin.y))")
            return fitted.origin
        }

        let protectedCaret = caret.insetBy(dx: -margin, dy: -margin)
        let clampedCandidates = candidates.map { candidate in
            (name: candidate.name, origin: clamp(candidate.origin, to: visible, width: width, height: height))
        }
        let safest = clampedCandidates.min { lhs, rhs in
            overlapArea(at: lhs.origin, with: protectedCaret, width: width, height: height)
                < overlapArea(at: rhs.origin, with: protectedCaret, width: width, height: height)
        } ?? (name: "clamped", origin: clamp(candidates[0].origin, to: visible, width: width, height: height))
        ClipRewindDiagnostics.log("panel.position source=caret placement=\(safest.name)-clamped x=\(Int(safest.origin.x)) y=\(Int(safest.origin.y))")
        return safest.origin
    }

    private func overlapArea(at origin: NSPoint, with rect: CGRect, width: CGFloat, height: CGFloat) -> CGFloat {
        let intersection = CGRect(origin: origin, size: CGSize(width: width, height: height)).intersection(rect)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        return intersection.width * intersection.height
    }

    private func caretBounds(for application: NSRunningApplication?) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }

        // Prefer the remembered app's focused element. System-wide focus stays
        // first only for Spotlight, which can own the field while NSWorkspace
        // still reports the last regular app as frontmost.
        var candidates: [(element: AXUIElement, pid: pid_t, bundle: String, source: String)] = []
        let systemWideElement = AXUIElementCreateSystemWide()
        var systemFocusedValue: CFTypeRef?
        let systemFocusResult = AXUIElementCopyAttributeValue(
            systemWideElement,
            kAXFocusedUIElementAttribute as CFString,
            &systemFocusedValue
        )
        var systemCandidate: (element: AXUIElement, pid: pid_t, bundle: String, source: String)?
        if systemFocusResult == .success, let systemFocusedValue {
            let element = systemFocusedValue as! AXUIElement
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success {
                let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid-\(pid)"
                systemCandidate = (element, pid, bundle, "system-wide")
                if bundle.localizedCaseInsensitiveContains("spotlight") {
                    candidates.append((element, pid, bundle, "system-wide"))
                }
            }
        }

        if let application {
            let appElement = AXUIElementCreateApplication(application.processIdentifier)
            // Chromium/Electron expose editable web content more reliably after
            // enhanced accessibility is enabled before querying focus.
            _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            var focusedValue: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(
                appElement,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            if result == .success, let focusedValue {
                candidates.append((focusedValue as! AXUIElement, application.processIdentifier, application.bundleIdentifier ?? "unknown", "target-app"))
            } else {
                ClipRewindDiagnostics.log("panel.anchor focused_element_unavailable app=\(application.bundleIdentifier ?? "unknown") axError=\(result.rawValue) systemError=\(systemFocusResult.rawValue)")
            }
        }

        if let systemCandidate,
           !systemCandidate.bundle.localizedCaseInsensitiveContains("spotlight") {
            candidates.append(systemCandidate)
        }

        for candidate in candidates {
            let ownerElement = AXUIElementCreateApplication(candidate.pid)
            // Chromium/Electron expose parts of their accessibility tree lazily.
            let enhancedResult = AXUIElementSetAttributeValue(
                ownerElement,
                "AXEnhancedUserInterface" as CFString,
                kCFBooleanTrue
            )

            var roleValue: CFTypeRef?
            var subroleValue: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(candidate.element, kAXRoleAttribute as CFString, &roleValue)
            _ = AXUIElementCopyAttributeValue(candidate.element, kAXSubroleAttribute as CFString, &subroleValue)
            let role = roleValue as? String ?? "unknown"
            let subrole = subroleValue as? String ?? "none"
            ClipRewindDiagnostics.log("panel.anchor focused_element source=\(candidate.source) app=\(candidate.bundle) role=\(role) subrole=\(subrole) enhancedError=\(enhancedResult.rawValue)")

            var rangeValue: CFTypeRef?
            let rangeResult = AXUIElementCopyAttributeValue(
                candidate.element,
                kAXSelectedTextRangeAttribute as CFString,
                &rangeValue
            )
            if rangeResult == .success, let rangeValue {
                var selectedRange = CFRange()
                if AXValueGetValue(rangeValue as! AXValue, .cfRange, &selectedRange), selectedRange.location >= 0 {
                    let caretIndex = selectedRange.location + selectedRange.length
                    let zeroLengthRange = CFRange(location: caretIndex, length: 0)
                    if let bounds = bounds(for: zeroLengthRange, in: candidate.element), bounds.height > 0, bounds.width <= 2 {
                        ClipRewindDiagnostics.log("panel.anchor source=insertion_range app=\(candidate.bundle) caretIndex=\(caretIndex) width=\(Int(bounds.width)) x=\(Int(bounds.minX)) y=\(Int(bounds.minY))")
                        return convertAXRectToAppKit(bounds)
                    }

                    if caretIndex > 0 {
                        let precedingCharacter = CFRange(location: caretIndex - 1, length: 1)
                        if let characterBounds = bounds(for: precedingCharacter, in: candidate.element) {
                            let caretRect = CGRect(x: characterBounds.maxX, y: characterBounds.minY, width: 1, height: characterBounds.height)
                            ClipRewindDiagnostics.log("panel.anchor source=preceding_character app=\(candidate.bundle) caretIndex=\(caretIndex) x=\(Int(caretRect.minX)) y=\(Int(caretRect.minY))")
                            return convertAXRectToAppKit(caretRect)
                        }
                    }
                }
            }

            let textInputRoles: Set<String> = [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                kAXComboBoxRole as String
            ]
            let isTextInput = textInputRoles.contains(role) || subrole == (kAXSearchFieldSubrole as String)
            guard isTextInput, let frame = frame(of: candidate.element) else {
                ClipRewindDiagnostics.log("panel.anchor no_text_caret app=\(candidate.bundle) role=\(role) rangeError=\(rangeResult.rawValue)")
                continue
            }

            // A text-area range needs real line geometry; a simple text-width
            // estimate is useful only for single-line controls such as search fields.
            let isSingleLine = role != (kAXTextAreaRole as String) || frame.height <= 80
            if isSingleLine, rangeResult == .success, let rangeValue {
                var selectedRange = CFRange()
                if AXValueGetValue(rangeValue as! AXValue, .cfRange, &selectedRange), selectedRange.location >= 0 {
                    let caretIndex = selectedRange.location + selectedRange.length
                    if let estimate = estimatedCaret(in: candidate.element, atUTF16Index: caretIndex, frame: frame) {
                        ClipRewindDiagnostics.log("panel.anchor source=estimated_text_range app=\(candidate.bundle) role=\(role) caretIndex=\(caretIndex) x=\(Int(estimate.minX))")
                        return convertAXRectToAppKit(estimate)
                    }
                }
            }

            ClipRewindDiagnostics.log("panel.anchor source=text_input_frame app=\(candidate.bundle) role=\(role) rangeError=\(rangeResult.rawValue)")
            return convertAXRectToAppKit(frame)
        }

        ClipRewindDiagnostics.log("panel.anchor no_focused_text_input systemError=\(systemFocusResult.rawValue)")
        return nil
    }

    private func estimatedCaret(in element: AXUIElement, atUTF16Index index: Int, frame: CGRect) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let text = value as? String else { return nil }
        let nsText = text as NSString
        let safeIndex = min(max(index, 0), nsText.length)
        let prefix = nsText.substring(to: safeIndex) as NSString
        let measuredWidth = prefix.size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        let leftInset = min(18, frame.width * 0.08)
        let x = min(frame.maxX - 1, max(frame.minX, frame.minX + leftInset + measuredWidth))
        return CGRect(x: x, y: frame.minY, width: 1, height: frame.height)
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
        ClipRewindDiagnostics.log("paste.begin entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue)")
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = frontmost
        }
        let target = lastExternalApp ?? previousApp
        previousApp = target
        let usesLatestTargetSnapshot = target?.processIdentifier == lastExternalApp?.processIdentifier
        let targetFocusedElement = usesLatestTargetSnapshot ? lastExternalFocusedElement : previousFocusedElement
        let targetFocusedRole = usesLatestTargetSnapshot ? lastExternalFocusedRole : previousFocusedRole
        ClipRewindDiagnostics.log("paste.target_capture bundle=\(target?.bundleIdentifier ?? "none") pid=\(target?.processIdentifier ?? 0) focusRole=\(targetFocusedRole ?? "unknown") snapshot=\(usesLatestTargetSnapshot ? "latest_app_activation" : "panel_open") frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
        let restored = monitor.restore(entry)
        ClipRewindDiagnostics.log("paste.restore result=\(restored) target=\(target?.bundleIdentifier ?? "none") accessibility=\(AXIsProcessTrusted())")
        guard restored else { return }
        guard AccessibilityPermission.isGranted else {
            _ = AccessibilityPermission.requestOnceIfNeeded()
            ClipRewindDiagnostics.log("paste.skipped reason=accessibility_permission_missing manual_paste_available=true")
            keyboardState.showingAccessibilityAlert = true
            return
        }
        let closePanel = UserDefaults.standard.bool(forKey: "ClipRewind2.CloseOnPaste")
        // Let the row's click finish before hiding the nonactivating panel.
        // Hiding it during the click can send that click to the window below.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            if closePanel { self?.dismiss() }
            let activationResult = target?.activate(options: []) ?? false
            if !closePanel {
                self?.panel.resignKey()
                ClipRewindDiagnostics.log("paste.panel_resign_key visible=\(self?.panel.isVisible ?? false) key=\(self?.panel.isKeyWindow ?? false)")
            }
            ClipRewindDiagnostics.log("paste.activate result=\(activationResult) targetActive=\(target?.isActive ?? false)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                if let targetFocusedElement,
                   ["AXTextField", "AXTextArea", "AXComboBox", "AXWebArea"].contains(targetFocusedRole ?? "") {
                    let focusResult = AXUIElementSetAttributeValue(
                        targetFocusedElement,
                        kAXFocusedAttribute as CFString,
                        kCFBooleanTrue
                    )
                    let currentElement = target.flatMap { self?.focusedElement(for: $0) }
                    let currentRole = self?.accessibilityRole(of: currentElement) ?? "unknown"
                    ClipRewindDiagnostics.log("paste.focus_restore result=\(focusResult.rawValue) roleBefore=\(targetFocusedRole ?? "unknown") roleAfter=\(currentRole)")
                } else {
                    ClipRewindDiagnostics.log("paste.focus_restore skipped role=\(targetFocusedRole ?? "unknown")")
                }
                let source = CGEventSource(stateID: .hidSystemState)
                let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
                let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
                down?.flags = .maskCommand
                up?.flags = .maskCommand
                if let target {
                    down?.postToPid(target.processIdentifier)
                    up?.postToPid(target.processIdentifier)
                    ClipRewindDiagnostics.log("paste.event created=\(down != nil && up != nil) route=target_pid pid=\(target.processIdentifier) active=\(target.isActive)")
                } else {
                    down?.post(tap: .cghidEventTap)
                    up?.post(tap: .cghidEventTap)
                    ClipRewindDiagnostics.log("paste.event created=\(down != nil && up != nil) route=global frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
                }
            }
        }
    }

}

@MainActor
private final class PanelKeyboardState: ObservableObject {
    @Published private(set) var selectedID: UUID?
    @Published var showingSettings = false
    @Published var showingAccessibilityAlert = false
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
    let onPanelHover: (Bool) -> Void
    let onActivity: () -> Void
    let onDragStart: () -> PanelDragSnapshot
    let onDrag: (PanelDragSnapshot) -> Void
    @State private var pointerIsOverInteractiveContent = false
    @State private var dragStartDecision: Bool?
    @State private var dragStartOrigin: PanelDragSnapshot?

    var body: some View {
        VStack(spacing: 0) {
            if keyboardState.showingSettings {
                settingsHeader
                ClipboardPreferencesView(manager: .shared, store: store, onInteractiveHover: { pointerIsOverInteractiveContent = $0 }, onIdleSettingsChange: onActivity)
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
        .alert("Accessibility Access Needed", isPresented: $keyboardState.showingAccessibilityAlert) {
            Button("Open System Settings") {
                onDismiss()
                AccessibilityPermission.openSettings()
            }
            Button("Paste Manually", role: .cancel) {
                onDismiss()
            }
        } message: {
            Text("ClipRewind can’t verify Accessibility access for the copy that’s currently running. In System Settings → Privacy & Security → Accessibility, make sure the enabled ClipRewind is the same copy you opened. If access is already enabled, quit and reopen that copy. The selected item is still on your clipboard, so you can paste manually with Command–V.")
        }
        .onHover(perform: onPanelHover)
        .simultaneousGesture(TapGesture().onEnded { onActivity() })
        .simultaneousGesture(
            DragGesture(minimumDistance: 4)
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
                    Text("ClipRewind").font(.system(size: 15, weight: .semibold))
                    Text("CLIPBOARD HISTORY").font(.system(size: 9, weight: .bold, design: .rounded)).tracking(1.15).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { keyboardState.showingSettings = true } label: { Image(systemName: "gearshape").font(.system(size: 12, weight: .medium)) }
                .buttonStyle(.plain).help("Settings").onHover { pointerIsOverInteractiveContent = $0 }
            Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).frame(width: 26, height: 26).background(.quaternary, in: Circle()) }
                .buttonStyle(.plain).onHover { pointerIsOverInteractiveContent = $0 }
        }.padding(.horizontal, 17).padding(.top, 16).padding(.bottom, 13)
    }

    private var settingsHeader: some View {
        HStack(spacing: 10) {
            Button { keyboardState.showingSettings = false } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
            }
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

@MainActor
private final class ClipboardTooltipPanelController {
    static let shared = ClipboardTooltipPanelController()

    private var panel: NSPanel?
    private var entryID: UUID?

    func show(entryID: UUID, text: String, anchor: CGRect, ownerWindow: NSWindow?, monospaced: Bool, onHover: @escaping (Bool) -> Void) {
        guard let ownerWindow,
              let contentView = ownerWindow.contentView,
              let screen = ownerWindow.screen ?? NSScreen.main else { return }
        let preferredWidth: CGFloat = 480
        let gap: CGFloat = 8
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let rightSpace = max(0, visible.maxX - ownerWindow.frame.maxX - gap)
        let leftSpace = max(0, ownerWindow.frame.minX - visible.minX - gap)
        let placeOnRight = rightSpace >= preferredWidth || (leftSpace < preferredWidth && rightSpace >= leftSpace)
        let availableSideSpace = placeOnRight ? rightSpace : leftSpace
        let width = min(preferredWidth, availableSideSpace)
        guard width >= 120 else { return }

        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            : NSFont.systemFont(ofSize: 11)
        let measured = (text as NSString).boundingRect(
            with: NSSize(width: width - 28, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let preferredHeight = ceil(measured.height) + 28
        let height = min(max(preferredHeight, 48), visible.height * 0.82)

        // SwiftUI global coordinates are converted through the hosting view so
        // the tooltip can be positioned in screen coordinates outside the main panel.
        let anchorRect = NSRect(x: anchor.minX, y: anchor.minY, width: anchor.width, height: anchor.height)
        let inWindow = contentView.convert(anchorRect, to: nil)
        let screenAnchor = ownerWindow.convertToScreen(inWindow)
        let x = placeOnRight ? ownerWindow.frame.maxX + gap : ownerWindow.frame.minX - gap - width
        let y = min(max(screenAnchor.maxY - height, visible.minY), visible.maxY - height)
        let frame = NSRect(x: x, y: y, width: width, height: height)

        let tooltipView = FloatingClipboardTooltip(text: text, monospaced: monospaced, onHover: onHover)
            .frame(width: width, height: height)
        if panel == nil {
            let tooltipPanel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            tooltipPanel.isFloatingPanel = true
            tooltipPanel.level = NSWindow.Level.popUpMenu
            tooltipPanel.collectionBehavior = [
                NSWindow.CollectionBehavior.canJoinAllSpaces,
                NSWindow.CollectionBehavior.fullScreenAuxiliary
            ]
            tooltipPanel.isOpaque = false
            tooltipPanel.backgroundColor = NSColor.clear
            tooltipPanel.hasShadow = true
            tooltipPanel.hidesOnDeactivate = false
            tooltipPanel.contentView = NSHostingView(rootView: tooltipView)
            panel = tooltipPanel
        } else {
            panel?.contentView = NSHostingView(rootView: tooltipView)
        }
        self.entryID = entryID
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }

    func hide(entryID: UUID) {
        guard self.entryID == entryID else { return }
        panel?.orderOut(nil)
        self.entryID = nil
    }
}

private struct FloatingClipboardTooltip: View {
    let text: String
    let monospaced: Bool
    let onHover: (Bool) -> Void

    var body: some View {
        ScrollView(.vertical) {
            Text(text)
                .font(.system(size: 11, design: monospaced ? .monospaced : .default))
                .foregroundStyle(Color(red: 0.12, green: 0.14, blue: 0.21))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(red: 0.95, green: 0.96, blue: 1.0))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(red: 0.35, green: 0.40, blue: 0.58), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onHover(perform: onHover)
    }
}

private final class ClipboardDragSourceView: NSView, NSDraggingSource {
    override var mouseDownCanMoveWindow: Bool { false }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}

private struct DragSourceViewCapture: NSViewRepresentable {
    let onCreate: (ClipboardDragSourceView) -> Void

    func makeNSView(context: Context) -> ClipboardDragSourceView {
        let view = ClipboardDragSourceView()
        DispatchQueue.main.async { onCreate(view) }
        return view
    }

    func updateNSView(_ nsView: ClipboardDragSourceView, context: Context) {}
}

@MainActor
private final class FileMediaThumbnailLoader: ObservableObject {
    @Published private(set) var image: NSImage?
    private var requestedURL: URL?

    func load(_ url: URL) {
        guard requestedURL != url else { return }
        requestedURL = url
        image = nil
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 128, height: 128),
            scale: 2,
            representationTypes: .thumbnail
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
            guard let thumbnail = representation?.nsImage else { return }
            Task { @MainActor [weak self] in
                guard self?.requestedURL == url else { return }
                self?.image = thumbnail
            }
        }
    }
}

private struct FileMediaThumbnail: View {
    let url: URL
    let fallback: NSImage
    @StateObject private var loader = FileMediaThumbnailLoader()

    var body: some View {
        Image(nsImage: loader.image ?? fallback)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: 58, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .onAppear { loader.load(url) }
            .onChange(of: url) { _, newURL in loader.load(newURL) }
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
    @State private var isExternalDrag = false
    @State private var dragSourceView: ClipboardDragSourceView?
    @State private var isCardHovered = false
    @State private var isTooltipHovered = false
    @State private var isTooltipVisible = false
    @State private var tooltipTask: Task<Void, Never>?
    @State private var tooltipAnchorFrame: CGRect = .zero

    private static let wordExpression = try! NSRegularExpression(pattern: "\\S+")

    var body: some View {
        cardRow
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { tooltipAnchorFrame = geometry.frame(in: .global) }
                        .onChange(of: geometry.frame(in: .global)) { _, frame in tooltipAnchorFrame = frame }
                }
            }
            .background {
                DragSourceViewCapture { dragSourceView = $0 }
                    .allowsHitTesting(false)
            }
        .onChange(of: isTooltipVisible) { _, visible in
            if visible { presentTooltip() }
            else { ClipboardTooltipPanelController.shared.hide(entryID: entry.id) }
        }
        .onChange(of: tooltipAnchorFrame) { _, _ in
            if isTooltipVisible { presentTooltip() }
        }
        .onDisappear { ClipboardTooltipPanelController.shared.hide(entryID: entry.id) }
        .onHover { isHovering in
            onHover(isHovering)
            cardHoverChanged(isHovering)
            if !isHovering {
                withAnimation(.snappy(duration: 0.18)) { actionsExpanded = false }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var cardRow: some View {
        HStack(spacing: 10) {
            Button {
                ClipRewindDiagnostics.log("ui.item_click entry=\(entry.id.uuidString) kind=\(entry.kind.rawValue)")
                onSelect()
                onPaste()
            } label: {
                HStack(spacing: 10) {
                if entry.kind == .image, let image = store.previewImage(for: entry) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 58, height: 52).clipShape(RoundedRectangle(cornerRadius: 9))
                } else if entry.kind == .files, let url = store.mediaPreviewURL(for: entry, at: 0) {
                    FileMediaThumbnail(url: url, fallback: store.fileIcon(for: entry, at: 0) ?? NSImage(size: NSSize(width: 58, height: 52)))
                } else if entry.kind == .files, let icon = store.fileIcon(for: entry, at: 0) {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: entry.kind == .files ? "doc" : "text.alignleft").font(.system(size: 15, weight: .medium)).foregroundStyle(.indigo).frame(width: 38, height: 38).background(.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(cardTitle)
                        .font(.system(size: 12, weight: .medium)).lineLimit(2).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                if let path = cardPath {
                    HStack(spacing: 5) {
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(cardTime)
                            .fixedSize()
                    }
                    .font(.system(size: 10, weight: .regular, design: .rounded))
                    .foregroundStyle(.tertiary)
                } else {
                    Text(cardTime).font(.system(size: 10, weight: .regular, design: .rounded)).foregroundStyle(.tertiary)
                }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
            .offset(x: actionsExpanded ? -5 : 0, y: dragOffset)
            }
            .buttonStyle(.plain)
            .simultaneousGesture(DragGesture(minimumDistance: 5)
                .onChanged { value in
                    guard !actionsExpanded else { return }
                    if dragStartIndex == nil {
                        dragStartIndex = store.entries.filter { $0.pinned == entry.pinned }.firstIndex(where: { $0.id == entry.id })
                        isExternalDrag = false
                        tooltipTask?.cancel()
                        isTooltipVisible = false
                    }

                    if !isExternalDrag,
                       let event = NSApp.currentEvent,
                       event.type == .leftMouseDragged,
                       beginExternalDrag(with: event) {
                        isExternalDrag = true
                        dragOffset = 0
                        return
                    }
                    if !isExternalDrag { dragOffset = value.translation.height }
                }
                .onEnded { value in
                    withAnimation(.snappy(duration: 0.2)) {
                        ClipRewindDiagnostics.log("ui.item_drag_end entry=\(entry.id.uuidString) deltaY=\(Int(value.translation.height)) external=\(isExternalDrag)")
                        if !isExternalDrag {
                            reorder(from: dragStartIndex, by: value.translation.height)
                        }
                        dragOffset = 0
                        dragStartIndex = nil
                        isExternalDrag = false
                    }
                    if isCardHovered { cardHoverChanged(true) }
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
                        .strokeBorder(selected ? Color.accentColor.opacity(0.65) : .clear, lineWidth: 1.5)
                }
                .shadow(color: .black.opacity(dragStartIndex != nil ? 0.18 : 0), radius: 8, y: 3)
        }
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

    private func beginExternalDrag(with event: NSEvent) -> Bool {
        guard let sourceView = dragSourceView,
              let window = sourceView.window,
              !window.frame.contains(NSEvent.mouseLocation) else { return false }

        let writers: [NSPasteboardWriting]
        let dragImage: NSImage
        switch entry.kind {
        case .text:
            guard let text = entry.text else { return false }
            writers = [text as NSString]
            dragImage = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Text") ?? NSImage(size: NSSize(width: 32, height: 32))
        case .image:
            guard let data = store.imageData(for: entry),
                  let image = NSImage(data: data),
                  let imageItem = ClipboardImagePasteboardItem.make(data: data) else { return false }
            writers = [imageItem]
            dragImage = image
        case .files:
            let urls = store.fileURLs(for: entry)
            guard !urls.isEmpty else { return false }
            writers = urls.map { $0 as NSURL }
            dragImage = store.fileIcon(for: entry, at: 0) ?? NSImage(systemSymbolName: "doc", accessibilityDescription: "File") ?? NSImage(size: NSSize(width: 32, height: 32))
        }

        let localPoint = sourceView.convert(event.locationInWindow, from: nil)
        let draggingItems = writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            let offset = CGFloat(index) * 4
            item.setDraggingFrame(
                NSRect(x: localPoint.x - 20 + offset, y: localPoint.y - 20 - offset, width: 40, height: 40),
                contents: dragImage
            )
            return item
        }
        guard !draggingItems.isEmpty else { return false }
        let session = sourceView.beginDraggingSession(with: draggingItems, event: event, source: sourceView)
        session.animatesToStartingPositionsOnCancelOrFail = true
        return true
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

    private var cardTitle: String {
        switch entry.kind {
        case .text: return (entry.text ?? "").replacingOccurrences(of: "\n", with: " ")
        case .image: return "Image"
        case .files:
            let names = entry.files ?? []
            guard let first = names.first?.displayName else { return "File" }
            return names.count > 1 ? "\(first) + \(names.count - 1) more" : first
        }
    }

    private var cardPath: String? {
        guard entry.kind == .files, let file = entry.files?.first else { return nil }
        return file.resolvedURL?.path ?? file.originalPath
    }

    private var cardTime: String { entry.createdAt.formatted(date: .omitted, time: .shortened) }

    private func presentTooltip() {
        guard let tooltipText else { return }
        ClipboardTooltipPanelController.shared.show(
            entryID: entry.id,
            text: tooltipText,
            anchor: tooltipAnchorFrame,
            ownerWindow: NSApp.keyWindow,
            monospaced: entry.kind == .text,
            onHover: tooltipHoverChanged
        )
    }

    private var tooltipText: String? {
        if entry.kind == .files {
            let files = entry.files ?? []
            guard !files.isEmpty else { return nil }
            return files.map { file in
                let path = file.resolvedURL?.path ?? file.originalPath
                return "Name: \(file.displayName)\nPath: \(path)"
            }.joined(separator: "\n\n")
        }
        guard entry.kind == .text, let text = entry.text else { return nil }
        let nsText = text as NSString
        let matches = Self.wordExpression.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard matches.count > 1_000, let lastVisibleWord = matches.dropFirst(999).first else { return text }
        return nsText.substring(to: NSMaxRange(lastVisibleWord.range)) + "\n… (first 1,000 words)"
    }

    private func cardHoverChanged(_ hovering: Bool) {
        isCardHovered = hovering
        tooltipTask?.cancel()
        guard dragStartIndex == nil else {
            isTooltipVisible = false
            return
        }
        guard tooltipText != nil else { return }
        if hovering {
            tooltipTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, isCardHovered else { return }
                withAnimation(.easeOut(duration: 0.12)) { isTooltipVisible = true }
            }
        } else {
            scheduleTooltipHide()
        }
    }

    private func tooltipHoverChanged(_ hovering: Bool) {
        isTooltipHovered = hovering
        tooltipTask?.cancel()
        if hovering, dragStartIndex == nil {
            withAnimation(.easeOut(duration: 0.12)) { isTooltipVisible = true }
            return
        }
        if !hovering, !isCardHovered { scheduleTooltipHide() }
    }

    private func scheduleTooltipHide() {
        guard !isTooltipHovered else { return }
        tooltipTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, !isCardHovered, !isTooltipHovered else { return }
            withAnimation(.easeIn(duration: 0.1)) { isTooltipVisible = false }
        }
    }
}

