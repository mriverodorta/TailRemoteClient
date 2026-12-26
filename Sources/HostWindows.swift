import TailRoveCore
import AppKit
import ServiceManagement

@MainActor final class HostWindows: ObservableObject {
    static let shared = HostWindows()
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "manageHostWindows")
    @Published private(set) var login = SMAppService.mainApp.status == .enabled
    @Published private(set) var status = "Off"
    @Published private(set) var trusted = AXIsProcessTrusted()
    @Published var loginError: String?
    @Published private(set) var viewer = CompanionPermissions()
    private let speakers = SpeakerHost()
    private let placement = WindowPlacement()
    private var workspaceSession: String?
    private var workspaceBusy = false
    private var workspaceWindows = WorkspaceWindows()
    private var monitor: Task<Void, Never>?
    private var endpoint: Endpoint?
    private var active: WindowScreen?
    private var failures = 0
    private var lastActive: pid_t?
    private var changed = Set<pid_t>()
    private var lastScan: ContinuousClock.Instant?
    private var sampledScreens = [WindowScreen]()

    private func scanTargets(_ screens: [WindowScreen]) -> [pid_t]? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let lastActive, front != lastActive { changed.insert(lastActive) }
        if let front { changed.insert(front) }
        lastActive = front
        if screens != sampledScreens || lastScan.map({ ContinuousClock.now - $0 >= .seconds(24) }) != false {
            sampledScreens = screens
            lastScan = .now
            changed.removeAll()
            return nil
        }
        let targets = Array(changed)
        changed.removeAll()
        return targets
    }

    var running: Bool { enabled || viewer.listening }

    private init() {
        // Freeze legacy grants before a future change to local window
        // management can accidentally enable new viewer privileges.
        if !viewer.peer.isEmpty && UserDefaults.standard.string(forKey: "approvedViewer") == nil { viewer.save() }
        if viewer.listening, let peer = try? Endpoint(viewer.peer) { speakers.start(peer) }
        if enabled { start() }
    }

    func authorize(_ next: CompanionPermissions) {
        guard next != viewer else { return }
        speakers.stop()
        if viewer.peer != next.peer || !next.windows { forgetWorkspace() }
        viewer = next
        next.save()
        if next.listening, let endpoint = try? Endpoint(next.peer) { speakers.start(endpoint) }
    }

    func permitsWindows(_ peer: String) -> Bool {
        enabled && viewer.windows && viewer.peer == peer && AXIsProcessTrusted()
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: "manageHostWindows")
        if value {
            start()
            if !trusted { requestAccess() }
        } else {
            forgetWorkspace()
            speakers.dragHost.stop()
            monitor?.cancel()
            monitor = nil
            lastScan = nil
            Task { await restore(); await placement.forget() }
            status = "Off"
        }
    }

    func requestAccess() {
        let options = ["AXTrustedCheckOptionPrompt": true]
        trusted = AXIsProcessTrustedWithOptions(options as CFDictionary)
        if enabled { start() }
    }

    func setLogin(_ value: Bool) {
        loginError = nil
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { loginError = error.localizedDescription }
        login = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval {
            loginError = "Allow TailRove in System Settings → General → Login Items."
        }
    }

    private func start() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let desktop = NSWorkspace.shared.notificationCenter
            let observers = [NSWorkspace.didLaunchApplicationNotification,
                             NSWorkspace.didTerminateApplicationNotification,
                             NSWorkspace.didWakeNotification,
                             NSWorkspace.didActivateApplicationNotification,
                             NSWorkspace.activeSpaceDidChangeNotification].map { name in
                desktop.addObserver(forName: name, object: nil, queue: .main) { _ in sink.yield(()) }
            }
            let display = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in sink.yield(()) }
            let fallback = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: self?.endpoint == nil ? .seconds(5) : .seconds(1)) }
                    catch { return }
                    sink.yield(())
                }
            }
            defer {
                fallback.cancel()
                sink.finish()
                for token in observers { desktop.removeObserver(token) }
                NotificationCenter.default.removeObserver(display)
            }
            sink.yield(())
            for await _ in events {
                guard !Task.isCancelled else { return }
                await self?.check()
            }
        }
    }

    private func show(_ text: String) {
        if status != text { status = text }
    }

    // Ask the installed host for its own URL only while its virtual display
    // exists. The status request is read-only and must identify this Mac.
    private nonisolated static func localEndpoint() async throws -> Endpoint {
        try Task.checkCancellation()
        return try await CompanionEndpoint.shared.resolve()
    }

    private var windowProcesses: [pid_t] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }.map(\.processIdentifier)
    }

    private func forgetWorkspace() {
        workspaceSession = nil
        workspaceWindows = WorkspaceWindows()
    }

    func workspace(_ action: WorkspaceAction, session: String, peer: String) async -> Bool {
        guard permitsWindows(peer), !workspaceBusy,
              action.opening || workspaceSession == session else { return false }
        let screens = WindowScreen.current()
        guard screens.count == 2, screens.contains(where: { $0.virtual }),
              screens.contains(where: { !$0.virtual }) else { return false }
        workspaceBusy = true
        defer { workspaceBusy = false }
        workspaceSession = session
        if active != nil { await restore() }
        guard !Task.isCancelled, workspaceSession == session else { return false }
        guard let result = await workspaceWindows.perform(action, screens: screens, processes: windowProcesses, valid: { [weak self] in
            self?.workspaceSession == session && self?.permitsWindows(peer) == true
        }) else { return false }
        guard !Task.isCancelled, workspaceSession == session else { return false }
        show((action.opening ? "Extended desktop · " : "Main display · ") + result.summary)
        return true
    }

    private func check() async {
        let access = AXIsProcessTrusted()
        if trusted != access { trusted = access }
        guard access else {
            forgetWorkspace()
            await placement.forget()
            lastScan = nil
            show("Waiting for Accessibility access")
            return
        }
        let screens = WindowScreen.current()
        guard let target = screens.first(where: { $0.virtual }) else {
            workspaceSession = nil
            if active != nil {
                // Wait for macOS to finish relocating windows off the removed screen.
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !WindowScreen.current().contains(where: { $0.virtual }) else { return }
                await restore()
            }
            endpoint = nil
            await placement.remember(screens: screens, processes: windowProcesses, changed: scanTargets(screens))
            guard !Task.isCancelled else { return }
            show("Ready for a virtual display")
            return
        }
        do {
            if endpoint == nil { endpoint = try await Self.localEndpoint() }
            guard let endpoint, !Task.isCancelled else { return }
            let host = try await Signaling(endpoint: endpoint).status()
            guard !Task.isCancelled, WindowScreen.current().contains(target) else { return }
            failures = 0
            if let tag = workspaceSession {
                // A parked desktop has one live stream, just like full-screen
                // matching. Only the latter should move every physical window.
                if host.sessions?.contains(where: { AudioLease.tag($0.id) == tag }) == true {
                    if !workspaceBusy {
                        await workspaceWindows.sample(screens: screens, processes: windowProcesses, changed: scanTargets(screens))
                    }
                    return
                }
                workspaceSession = nil
            }
            guard host.streamingVirtualDisplay else {
                await restore()
                show("Waiting for a virtual display session")
                return
            }
            if active != target {
                active = target
                let count = await placement.move(to: target, screens: screens, processes: windowProcesses)
                if !Task.isCancelled { show(count == 1 ? "Managing 1 window" : "Managing \(count) windows") }
            }
        } catch {
            guard !Task.isCancelled else { return }
            endpoint = nil
            failures += 1
            if failures >= 3 { await restore() }
            show("Waiting for TailRemote on this Mac")
        }
    }

    private func restore() async {
        guard active != nil else { return }
        active = nil
        await placement.restore(screens: WindowScreen.current())
    }

    func stop() async {
        speakers.stop()
        monitor?.cancel()
        monitor = nil
        await placement.restore(screens: WindowScreen.current())
    }
}
