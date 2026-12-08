import AppKit
import Carbon
import Combine
import ServiceManagement
import SwiftUI

struct ShortcutBinding: Equatable {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags

    static let defaultBinding = ShortcutBinding(keyCode: UInt16(kVK_ANSI_V), modifiers: [.control])
    static let previousDefaultBinding = ShortcutBinding(keyCode: UInt16(kVK_ANSI_V), modifiers: [.option, .command])

    var displayName: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        if modifiers.contains(.function) { result += "fn " }
        return result + Self.keyName(for: keyCode)
    }

    static func keyName(for keyCode: UInt16) -> String {
        let names: [UInt16: String] = [
            UInt16(kVK_ANSI_A): "A", UInt16(kVK_ANSI_B): "B", UInt16(kVK_ANSI_C): "C",
            UInt16(kVK_ANSI_D): "D", UInt16(kVK_ANSI_E): "E", UInt16(kVK_ANSI_F): "F",
            UInt16(kVK_ANSI_G): "G", UInt16(kVK_ANSI_H): "H", UInt16(kVK_ANSI_I): "I",
            UInt16(kVK_ANSI_J): "J", UInt16(kVK_ANSI_K): "K", UInt16(kVK_ANSI_L): "L",
            UInt16(kVK_ANSI_M): "M", UInt16(kVK_ANSI_N): "N", UInt16(kVK_ANSI_O): "O",
            UInt16(kVK_ANSI_P): "P", UInt16(kVK_ANSI_Q): "Q", UInt16(kVK_ANSI_R): "R",
            UInt16(kVK_ANSI_S): "S", UInt16(kVK_ANSI_T): "T", UInt16(kVK_ANSI_U): "U",
            UInt16(kVK_ANSI_V): "V", UInt16(kVK_ANSI_W): "W", UInt16(kVK_ANSI_X): "X",
            UInt16(kVK_ANSI_Y): "Y", UInt16(kVK_ANSI_Z): "Z", UInt16(kVK_Space): "Space",
            UInt16(kVK_Return): "Return", UInt16(kVK_Tab): "Tab", UInt16(kVK_Escape): "Esc",
            UInt16(kVK_Delete): "Delete", UInt16(kVK_ForwardDelete): "Forward Delete"
        ]
        return names[keyCode] ?? "Key \(keyCode)"
    }
}

private enum ShortcutChoice: String, Hashable {
    case controlV
    case optionCommandV
    case custom
}

@MainActor
final class ShortcutManager: ObservableObject {
    static let shared = ShortcutManager()

    @Published private(set) var binding: ShortcutBinding
    @Published private(set) var statusMessage = ""
    var onToggle: (() -> Void)?

    private let defaults = UserDefaults.standard
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var globalMonitor: Any?
    private var hotKeyID = EventHotKeyID(signature: OSType(0x43525744), id: 1)

    private init() {
        if let keyCode = defaults.object(forKey: "ClipRewind2.ShortcutKeyCode") as? NSNumber,
           let modifierRawValue = defaults.object(forKey: "ClipRewind2.ShortcutModifiers") as? NSNumber {
            binding = ShortcutBinding(keyCode: keyCode.uint16Value, modifiers: NSEvent.ModifierFlags(rawValue: modifierRawValue.uintValue))
        } else {
            binding = .defaultBinding
        }
    }

    func start(onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        installCarbonHandlerIfNeeded()
        registerCurrentBinding()
    }

    func setBinding(_ binding: ShortcutBinding) {
        guard binding != self.binding else { return }
        self.binding = binding
        defaults.set(NSNumber(value: binding.keyCode), forKey: "ClipRewind2.ShortcutKeyCode")
        defaults.set(NSNumber(value: binding.modifiers.rawValue), forKey: "ClipRewind2.ShortcutModifiers")
        registerCurrentBinding()
    }

    private func registerCurrentBinding() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef); self.hotKeyRef = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }

        if binding.modifiers.contains(.function) {
            let keyCode = binding.keyCode
            let expectedFlags = relevantFlags(binding.modifiers)
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let eventFlags = event.modifierFlags.intersection(Self.shortcutFlags)
                guard event.keyCode == keyCode, eventFlags == expectedFlags else { return }
                Task { @MainActor in self?.onToggle?() }
            }
            statusMessage = AXIsProcessTrusted()
                ? "Fn shortcuts are active globally."
                : "Fn shortcuts require Accessibility access. The menu bar item remains available."
            return
        }

        var modifiers: UInt32 = 0
        if binding.modifiers.contains(.command) { modifiers |= UInt32(cmdKey) }
        if binding.modifiers.contains(.option) { modifiers |= UInt32(optionKey) }
        if binding.modifiers.contains(.control) { modifiers |= UInt32(controlKey) }
        if binding.modifiers.contains(.shift) { modifiers |= UInt32(shiftKey) }
        let result = RegisterEventHotKey(UInt32(binding.keyCode), modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        statusMessage = result == noErr ? "Shortcut is active globally." : "That shortcut could not be registered. The menu bar item remains available."
    }

    private func installCarbonHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return noErr }
            let owner = Unmanaged<ShortcutManager>.fromOpaque(userData).takeUnretainedValue()
            var identifier = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            if identifier.id == 1 { Task { @MainActor in owner.onToggle?() } }
            return noErr
        }, 1, &type, context, &eventHandler)
    }

    private static let shortcutFlags: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    private func relevantFlags(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags { flags.intersection(Self.shortcutFlags) }
}

@MainActor
final class LaunchAtLoginManager: ObservableObject {
    static let shared = LaunchAtLoginManager()
    private static let preferenceKey = "ClipRewind2.LaunchAtLogin"

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var statusMessage = ""

    private let service = SMAppService.mainApp
    private let defaults = UserDefaults.standard

    private init() {
        status = service.status
    }

    var isEnabled: Bool {
        (defaults.object(forKey: Self.preferenceKey) as? Bool) ?? true
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.preferenceKey)
        applyPreference()
    }

    func applyPreference() {
        if isEnabled {
            if service.status != .enabled && service.status != .requiresApproval {
                do { try service.register() }
                catch { statusMessage = "Could not enable startup: \(error.localizedDescription)" }
            }
        } else if service.status != .notRegistered {
            do { try service.unregister() }
            catch { statusMessage = "Could not disable startup: \(error.localizedDescription)" }
        }
        refreshStatus()
    }

    func refreshStatus() {
        status = service.status
        if !isEnabled {
            statusMessage = "ClipRewind will not open automatically."
        } else {
            switch status {
            case .enabled:
                statusMessage = "ClipRewind opens when you log in."
            case .requiresApproval:
                statusMessage = "Allow ClipRewind in System Settings → General → Login Items."
            case .notRegistered:
                statusMessage = "ClipRewind could not register as a login item."
            case .notFound:
                statusMessage = "Login item service is unavailable for this app location."
            @unknown default:
                statusMessage = "Check System Settings → General → Login Items."
            }
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

struct ClipboardPreferencesView: View {
    @ObservedObject var manager: ShortcutManager
    @ObservedObject var store: HistoryStore
    let onInteractiveHover: (Bool) -> Void
    @State private var recording = false
    @State private var shortcutChoice: ShortcutChoice
    @ObservedObject private var launchAtLoginManager = LaunchAtLoginManager.shared
    @AppStorage("ClipRewind2.LaunchAtLogin") private var launchAtLogin = true
    @AppStorage("ClipRewind2.TrackFiles") private var trackCopiedFiles = false
    @AppStorage("ClipRewind2.HideSecrets") private var hideSecrets = false
    @State private var maxItemsDraft = ""
    @State private var confirmingClearUnpinned = false
    @FocusState private var maxItemsFieldFocused: Bool
    @AppStorage("ClipRewind2.AutoCloseSeconds") private var autoCloseSeconds = 0
    @AppStorage("ClipRewind2.FadeOutSeconds") private var fadeOutSeconds = 2
    @AppStorage("ClipRewind2.CloseOnPaste") private var closeOnPaste = true
    let onIdleSettingsChange: () -> Void

    init(manager: ShortcutManager, store: HistoryStore, onInteractiveHover: @escaping (Bool) -> Void = { _ in }, onIdleSettingsChange: @escaping () -> Void = {}) {
        self.manager = manager
        self.store = store
        self.onInteractiveHover = onInteractiveHover
        self.onIdleSettingsChange = onIdleSettingsChange
        let currentBinding = manager.binding
        if currentBinding == .defaultBinding {
            _shortcutChoice = State(initialValue: .controlV)
        } else if currentBinding == .previousDefaultBinding {
            _shortcutChoice = State(initialValue: .optionCommandV)
        } else {
            _shortcutChoice = State(initialValue: .custom)
        }
    }

    private var maxItemsBinding: Binding<Int> {
        Binding(
            get: { store.maxItems },
            set: { store.setMaxItems($0) }
        )
    }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 4) {
                Text("OPEN CLIPBOARD HISTORY")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Open shortcut").font(.system(size: 13, weight: .medium))
                        Text("Choose a preset or use a custom shortcut.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: 190, alignment: .leading)
                    Spacer(minLength: 0)
                    Picker("Open shortcut", selection: $shortcutChoice) {
                        Text("⌃V").tag(ShortcutChoice.controlV)
                        Text("⌥⌘V").tag(ShortcutChoice.optionCommandV)
                        Text("Custom").tag(ShortcutChoice.custom)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .frame(width: 132, alignment: .trailing)
                    .layoutPriority(1)
                    .onHover(perform: onInteractiveHover)
                    .onChange(of: shortcutChoice) { _, choice in selectShortcut(choice) }
                }
                Text(manager.statusMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if shortcutChoice == .custom {
                    HStack {
                        Spacer(minLength: 0)
                        ZStack {
                            RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor))
                            RoundedRectangle(cornerRadius: 8).strokeBorder(recording ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: 1)
                            Text(recording ? "Press keys…" : manager.binding.displayName)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .padding(.horizontal, 10)
                            ShortcutRecorder(binding: manager.binding, recording: $recording) { manager.setBinding($0) }
                        }
                        .frame(width: 132, height: 36)
                        .help("Click, then press a combination. Press Escape to cancel.")
                        .onHover(perform: onInteractiveHover)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("GENERAL").font(.system(size: 10, weight: .bold, design: .rounded)).tracking(0.8).foregroundStyle(.secondary)
                Toggle("Open ClipRewind at startup", isOn: $launchAtLogin)
                    .toggleStyle(.switch)
                    .onHover(perform: onInteractiveHover)
                    .onChange(of: launchAtLogin) { _, enabled in launchAtLoginManager.setEnabled(enabled) }
                Text(launchAtLoginManager.statusMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if launchAtLogin && launchAtLoginManager.status == .requiresApproval {
                    Button("Open Login Items Settings") { launchAtLoginManager.openLoginItemsSettings() }
                        .buttonStyle(.link)
                        .font(.system(size: 10))
                        .onHover(perform: onInteractiveHover)
                }
                Toggle("Track copied files and folders", isOn: $trackCopiedFiles)
                    .toggleStyle(.switch)
                    .onHover(perform: onInteractiveHover)
                Text("When enabled, Finder file copies appear in history. Text and images are always tracked.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Hide secrets", isOn: $hideSecrets)
                    .toggleStyle(.switch)
                    .onHover(perform: onInteractiveHover)
                Text("Replace values assigned to password, token, key, secret, or credential fields on the clipboard and in new history clips. Standalone values are unchanged.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                Text("PANEL").font(.system(size: 10, weight: .bold, design: .rounded)).tracking(0.8).foregroundStyle(.secondary)
                HStack {
                    Text("Close after inactivity")
                    Spacer()
                    Picker("Close after inactivity", selection: $autoCloseSeconds) {
                        Text("1 second").tag(1)
                        Text("3 seconds").tag(3)
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                        Text("15 seconds").tag(15)
                        Text("20 seconds").tag(20)
                        Text("Never").tag(0)
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .frame(width: 132, alignment: .trailing)
                    .onHover(perform: onInteractiveHover)
                    .onChange(of: autoCloseSeconds) { _, value in
                        if value > 0 { fadeOutSeconds = 2 }
                        onIdleSettingsChange()
                    }
                }
                HStack {
                    Text("Fade out")
                    Spacer()
                    Picker("Fade out", selection: $fadeOutSeconds) {
                        Text("No fade").tag(0)
                        ForEach(1...5, id: \.self) { seconds in Text("\(seconds) seconds").tag(seconds) }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .frame(width: 132, alignment: .trailing)
                    .disabled(autoCloseSeconds == 0)
                    .onHover(perform: onInteractiveHover)
                    .onChange(of: fadeOutSeconds) { _, _ in onIdleSettingsChange() }
                }
                Toggle("Close after paste", isOn: $closeOnPaste)
                    .toggleStyle(.switch)
                    .onHover(perform: onInteractiveHover)
                Text("The panel stays open while your pointer is over it. Fade out starts after the inactivity delay.")
                    .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                Text("HISTORY").font(.system(size: 10, weight: .bold, design: .rounded)).tracking(0.8).foregroundStyle(.secondary)
                HStack {
                    Text("Maximum items")
                    Spacer()
                    TextField("1–100", text: $maxItemsDraft)
                        .frame(width: 62)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .focused($maxItemsFieldFocused)
                        .onSubmit(commitMaxItemsDraft)
                        .onChange(of: maxItemsFieldFocused) { wasFocused, isFocused in
                            if wasFocused && !isFocused { commitMaxItemsDraft() }
                        }
                        .onChange(of: store.maxItems) { _, value in
                            if !maxItemsFieldFocused { maxItemsDraft = String(value) }
                        }
                        .help("Enter a whole number from 1 to 100")
                    Stepper("Adjust maximum items", value: maxItemsBinding, in: 1...100)
                        .labelsHidden()
                        .fixedSize()
                }
                .onHover(perform: onInteractiveHover)
                Text("Pinned items count toward this limit and stay until you unpin or delete them. If pinned items alone exceed the limit, they are all kept.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Clear Unpinned History")
                            .font(.system(size: 12, weight: .medium))
                        Text("Remove unpinned items. Pinned items stay.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        confirmingClearUnpinned = true
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!store.entries.contains(where: { !$0.pinned }))
                    .onHover(perform: onInteractiveHover)
                }
            }
            HStack {
                Spacer()
                Button("Restore Defaults") {
                    manager.setBinding(.defaultBinding)
                    store.setMaxItems(25)
                    trackCopiedFiles = false
                    hideSecrets = false
                    autoCloseSeconds = 0
                    fadeOutSeconds = 2
                    closeOnPaste = true
                    onIdleSettingsChange()
                }
                .controlSize(.small)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                Text("SUPPORT")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Support ClipRewind")
                            .font(.system(size: 12, weight: .medium))
                        Text("Enjoying the app? Buy me a coffee to support development.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        if let url = URL(string: "https://buymeacoffee.com/claudiovigliarolo") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label("Buy me a coffee", systemImage: "cup.and.saucer.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .onHover(perform: onInteractiveHover)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .fixedSize(horizontal: false, vertical: true)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onHover(perform: onInteractiveHover)
        .onAppear {
            maxItemsDraft = String(store.maxItems)
            launchAtLoginManager.refreshStatus()
        }
        .onChange(of: manager.binding) { _, binding in
            if binding == .defaultBinding {
                shortcutChoice = .controlV
            } else if binding == .previousDefaultBinding {
                shortcutChoice = .optionCommandV
            } else {
                shortcutChoice = .custom
            }
        }
        .confirmationDialog("Clear unpinned clipboard history?", isPresented: $confirmingClearUnpinned, titleVisibility: .visible) {
            Button("Clear Unpinned History", role: .destructive) { store.clearUnpinned() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This permanently removes all unpinned items. Pinned items will remain.")
        }
    }

    private func commitMaxItemsDraft() {
        guard let enteredValue = Int(maxItemsDraft.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            maxItemsDraft = String(store.maxItems)
            return
        }
        let clampedValue = min(max(enteredValue, 1), 100)
        store.setMaxItems(clampedValue)
        maxItemsDraft = String(clampedValue)
    }

    private func selectShortcut(_ choice: ShortcutChoice) {
        switch choice {
        case .controlV:
            manager.setBinding(.defaultBinding)
        case .optionCommandV:
            manager.setBinding(.previousDefaultBinding)
        case .custom:
            break
        }
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    let binding: ShortcutBinding
    @Binding var recording: Bool
    let onCapture: (ShortcutBinding) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderView {
        let view = ShortcutRecorderView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: ShortcutRecorderView, context: Context) { update(nsView) }

    private func update(_ view: ShortcutRecorderView) {
        view.onBegin = { recording = true }
        view.onCancel = { recording = false }
        view.onCapture = { keyCode, modifiers in
            guard !modifiers.isEmpty else { return }
            onCapture(ShortcutBinding(keyCode: keyCode, modifiers: modifiers))
            recording = false
        }
        view.recording = recording
    }

    final class ShortcutRecorderView: NSView {
        var recording = false
        var onBegin: (() -> Void)?
        var onCancel: (() -> Void)?
        var onCapture: ((UInt16, NSEvent.ModifierFlags) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { self }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            onBegin?()
        }
        override func keyDown(with event: NSEvent) {
            guard recording else { super.keyDown(with: event); return }
            if event.keyCode == UInt16(kVK_Escape) { onCancel?(); return }
            let flags = event.modifierFlags.intersection(ShortcutManager.shortcutFlagsForRecording)
            onCapture?(event.keyCode, flags)
        }
    }
}

private extension ShortcutManager {
    static var shortcutFlagsForRecording: NSEvent.ModifierFlags { [.command, .option, .control, .shift, .function] }
}
