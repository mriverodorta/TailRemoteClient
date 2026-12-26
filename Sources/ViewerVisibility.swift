import SwiftUI
import Carbon.HIToolbox

struct ViewerShortcut: Equatable, Codable {
    let code: UInt16
    let bits: UInt8
    static let standard = Self(53, [.control, .option, .shift, .command])

    init(_ code: UInt16, _ flags: NSEvent.ModifierFlags) {
        self.code = code
        bits = flags.wireBits & 15
    }

    func matches(_ key: UInt16, flags: NSEvent.ModifierFlags, hyper: Bool = false) -> Bool {
        code == key && bits == (hyper ? 15 : flags.wireBits & 15)
    }

    var carbonModifiers: UInt32 {
        var result: UInt32 = 0
        if bits & 1 != 0 { result |= UInt32(shiftKey) }
        if bits & 2 != 0 { result |= UInt32(controlKey) }
        if bits & 4 != 0 { result |= UInt32(optionKey) }
        if bits & 8 != 0 { result |= UInt32(cmdKey) }
        return result
    }

    private var functionKey: Bool {
        guard let key = Keyboard.keys[code], key.first == "F" else { return false }
        return Int(key.dropFirst()) != nil
    }

    var problem: String? {
        guard bits <= 15, Keyboard.keys[code] != nil, Keyboard.modifiers[code] == nil else {
            return "Choose a key other than a modifier or media key."
        }
        guard bits != 0 || functionKey else {
            return "Include a modifier or use a function key."
        }
        if matches(53, flags: [.command, .option]) { return "macOS reserves this shortcut for Force Quit." }
        if matches(29, flags: [.control, .option, .command]) {
            return "Reset to Fit uses this shortcut. Choose another in Settings → Input."
        }
        if matches(ShortcutChoice.capture.code, flags: [.control, .option, .shift]) ||
           matches(ShortcutChoice.full.code, flags: [.control, .command]) ||
           (bits == 10 && [29,18,19,20,21,23,22,26,28,25].contains(code)) {
            return "Another viewer control uses this shortcut."
        }
        return nil
    }

    var label: String {
        let prefix = [(2,"⌃"), (4,"⌥"), (1,"⇧"), (8,"⌘")].compactMap {
            bits & UInt8($0.0) == 0 ? nil : $0.1
        }.joined()
        let names: [UInt16:String] = [24:"=",27:"−",30:"]",33:"[",36:"↩",39:"'",41:";",42:"\\",
            43:",",44:"/",47:".",48:"⇥",49:"Space",50:"`",51:"⌫",53:"Esc",117:"⌦",
            123:"←",124:"→",125:"↓",126:"↑"]
        let name = names[code] ?? Keyboard.keys[code] ?? "?"
        return prefix + (name.hasPrefix("Key") || name.hasPrefix("Digit") ? String(name.suffix(1)) : name)
    }
}

// macOS owns the global shortcut, including while another app is active.
// No background keyboard monitor or extra Accessibility permission is needed.
@MainActor final class ViewerVisibility: NSObject, ObservableObject {
    static let shared = ViewerVisibility()
    private static let preference = "viewerVisibilityShortcut"
    nonisolated private static let signature: UInt32 = 0x54525657 // TRVW
    private let stages = NSHashTable<StageView>.weakObjects()
    private weak var previous: StageView?
    private var resume = false
    private var restoring = false
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var serial: UInt32 = 0
    private var pressed = false
    private var recorder: Any?
    @Published private(set) var shortcut: ViewerShortcut?
    @Published private(set) var recording = false
    @Published private(set) var message: String?
    @Published private(set) var available = false
    private(set) var switching = false
    @Published private(set) var hidden = false

    private override init() {
        super.init()
        let saved = UserDefaults.standard.data(forKey: Self.preference)
        if let saved {
            shortcut = try? JSONDecoder().decode(ViewerShortcut?.self, from: saved)
        } else { shortcut = .standard }
    }

    func start() {
        guard handler == nil else { return }
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == ViewerVisibility.signature else { return OSStatus(eventNotHandledErr) }
            let number = id.id
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { ViewerVisibility.shared.receive(number, down: down) }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 2, &events, nil, &handler)
        NotificationCenter.default.addObserver(self, selector: #selector(didHide),
            name: NSApplication.didHideNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(didUnhide),
            name: NSApplication.didUnhideNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(cancelRecording),
            name: NSApplication.willResignActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(restoreFocus),
            name: NSApplication.didBecomeActiveNotification, object: NSApp)
        refresh()
    }

    func attach(_ stage: StageView) {
        stages.add(stage)
        refresh()
        if let message, registration == nil { stage.desktop.showNotice(message) }
    }

    func detach(_ stage: StageView) {
        guard stages.contains(stage) else { return }
        stages.remove(stage)
        refresh()
    }

    private func register(_ key: ViewerShortcut) -> Bool {
        serial &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: serial)
        return handler != nil && RegisterEventHotKey(UInt32(key.code), key.carbonModifiers, id,
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &registration) == noErr
    }

    private func unregister() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        pressed = false
    }

    private func refresh() {
        let needed = !stages.allObjects.isEmpty || switching || (NSApp.isHidden && available)
        if available != needed { available = needed }
        guard needed, !recording, let shortcut else { unregister(); return }
        guard registration == nil else { return }
        if let problem = shortcut.problem { message = problem }
        else if !register(shortcut) { message = "Shortcut unavailable. Choose another in Settings → Input." }
        else { message = nil }
    }

    private func receive(_ number: UInt32, down: Bool) {
        guard number == serial, registration != nil else { return }
        let fire = down && !pressed
        pressed = down
        if fire { toggle() }
    }

    // The capture tap runs before the system hotkey dispatcher. Consume the
    // chord locally, including the synthetic Hyper modifiers from F20.
    func intercept(_ code: UInt16, flags: NSEvent.ModifierFlags, hyper: Bool, repeated: Bool) -> Bool {
        guard registration != nil, shortcut?.matches(code, flags: flags, hyper: hyper) == true else { return false }
        if !repeated {
            let number = serial
            DispatchQueue.main.async { [weak self] in
                guard let self, number == serial, registration != nil, !NSApp.isHidden else { return }
                toggle()
            }
        }
        return true
    }

    func toggle() {
        guard !switching, available, !recording else { return }
        if NSApp.isHidden {
            NSApp.unhide(nil)
            // The user explicitly requested the viewers. Cooperative activation
            // can leave the previous local app in front after unhiding.
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // Preserve AppKit's window ordering, child relationships, minimized
        // windows and Space assignments. Never leave full screen or disconnect.
        let viewers = stages.allObjects
        guard !viewers.isEmpty else { return }
        switching = true
        restoring = false
        previous = viewers.first { $0.desktop.window?.isKeyWindow == true }
        resume = previous?.capturesShortcuts == true
        for stage in viewers {
            stage.pauseCapture()
            stage.desktop.releaseInput()
            (stage.desktop.window as? DisplayWindow)?.restorePresentation()
        }
        NSApp.hide(nil)
        switching = false
    }

    @objc private func didHide() { hidden = true }

    @objc private func didUnhide() {
        hidden = false
        refresh()
        restoring = previous != nil
        restoreFocus()
    }

    // AppKit can choose a different key window after didUnhide when several
    // borderless children return together. Finish after activation settles.
    @objc private func restoreFocus() {
        guard restoring else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, restoring, NSApp.isActive, !NSApp.isHidden else { return }
            restoring = false
            let stage = previous
            let restoreCapture = resume
            previous = nil
            resume = false
            guard let stage, stages.contains(stage), let panel = stage.desktop.window,
                  panel.isVisible, !panel.isMiniaturized, panel.attachedSheet == nil else { return }
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(stage.desktop)
            (panel as? DisplayWindow)?.updatePresentation()
            if restoreCapture && panel.isKeyWindow { stage.resumeCapture(on: .click) }
        }
    }

    func beginRecording() {
        guard !recording, let window = NSApp.keyWindow else { return }
        unregister()
        message = nil
        recording = true
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, window.isKeyWindow, event.window === window else {
                self?.cancelRecording()
                return event
            }
            if !event.isARepeat {
                let key = ViewerShortcut(event.keyCode, event.modifierFlags)
                if key.code == 53 && key.bits == 0 { self.cancelRecording() }
                else { self.choose(key) }
            }
            return nil
        }
    }

    @objc func cancelRecording() {
        guard recording else { return }
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        recording = false
        message = nil
        refresh()
    }

    func choose(_ key: ViewerShortcut?) {
        if let key {
            if let problem = key.problem { message = problem; return }
            unregister()
            guard register(key) else {
                cancelRecording()
                refresh()
                message = "Shortcut unavailable. Choose a different combination."
                return
            }
        } else { unregister() }
        shortcut = key
        UserDefaults.standard.set(try? JSONEncoder().encode(key), forKey: Self.preference)
        message = nil
        cancelRecording()
        refresh()
    }
}

struct ViewerShortcutRow: View {
    @ObservedObject private var visibility = ViewerVisibility.shared
    var body: some View {
        LabeledContent("Hide or show all remote windows") {
            Button(visibility.recording ? "Press shortcut…" : visibility.shortcut?.label ?? "Record shortcut") {
                if visibility.recording { visibility.cancelRecording() }
                else { visibility.beginRecording() }
            }
            .monospacedDigit()
            .accessibilityLabel("Record hide or show shortcut")
            .accessibilityValue(visibility.shortcut?.label ?? "Off")
            .help("Click to record a shortcut. Press Escape to cancel.")
            Menu {
                if visibility.recording { Button("Cancel") { visibility.cancelRecording() } }
                Button("Restore Default (⌃⌥⇧⌘Esc)") { visibility.choose(.standard) }
                Button("Disable Shortcut") { visibility.choose(nil) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Hide shortcut options")
        }
        .onDisappear { visibility.cancelRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            visibility.cancelRecording()
        }
        if let message = visibility.message {
            Text(message).foregroundStyle(.orange)
        } else {
            Text(visibility.recording ? "Press a key combination, or Escape to cancel." : visibility.shortcut == nil ?
                 "Use the Window menu to hide all remote windows." :
                 "Works from any app while connected. Hiding pauses input capture and keeps all displays connected.")
                .foregroundStyle(.secondary)
        }
    }
}

struct ViewerVisibilityCommand: View {
    @ObservedObject private var visibility = ViewerVisibility.shared
    var body: some View {
        if visibility.available {
            Button(visibility.hidden ? "Show All Remote Windows" : "Hide All Remote Windows") {
                visibility.toggle()
            }
        }
    }
}
