import SwiftUI

@MainActor final class UpdateCenter: ObservableObject {
    static let shared = UpdateCenter()
    static let automaticKey = "checkGitHubReleases"
    @Published private(set) var offer: GitHubRelease?
    @Published private(set) var staged: ReleaseImage?
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var progress: Double?
    private var operation: Task<Void, Never>?
    private var token = UUID()
    private var panel: NSPanel?
    private var timer: Task<Void, Never>?
    private var reopen = false
    private let defaults = UserDefaults.standard
    private let lastCheck = "lastViewerReleaseCheck"
    private let checkedVersion = "lastCheckedViewerVersion"
    private let failure = "viewerInstallFailure"

    var pending: Bool { staged != nil }
    var available: Bool { offer != nil || pending || defaults.string(forKey: failure) != nil }

    static var publicChannel: Bool {
        #if PUBLIC_RELEASE
        true
        #else
        false
        #endif
    }

    func start() {
        guard Self.publicChannel else { return }
        defaults.register(defaults: [Self.automaticKey: true])
        timer = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkIfDue()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func checkIfDue() {
        guard Self.publicChannel, defaults.bool(forKey: Self.automaticKey), !pending, panel == nil,
              defaults.string(forKey: failure) == nil,
              ReleaseSchedule.due(current: GitHubRelease.installed, checked: defaults.string(forKey: checkedVersion),
                                  last: defaults.double(forKey: lastCheck), now: Date().timeIntervalSince1970) else { return }
        check()
    }

    func check() {
        guard Self.publicChannel, !busy, !pending else { return }
        busy = true
        message = "Checking GitHub…"
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let result = try await GitHubRelease.check()
                try Task.checkCancellation()
                offer = result
                defaults.set(Date().timeIntervalSince1970, forKey: lastCheck)
                defaults.set(GitHubRelease.installed, forKey: checkedVersion)
                message = offer == nil ? "You have the latest version." : ""
            } catch { message = error.localizedDescription }
        }
    }

    func present(manual: Bool = false) {
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        if let error = defaults.string(forKey: failure) {
            defaults.removeObject(forKey: failure)
            message = error
        } else if manual && !pending { check() }
        let window = NSPanel(contentViewController: NSHostingController(rootView: UpdateDialog(center: self)))
        window.title = "Software Update"
        window.styleMask = [.titled, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        panel = window
        if let parent = NSApp.keyWindow, parent.attachedSheet == nil, parent.sheetParent == nil, parent.canBecomeMain {
            parent.beginSheet(window)
        } else {
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func dismiss() {
        guard let panel else { return }
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.close() }
        self.panel = nil
    }

    func cancelTransfer() {
        guard busy else { return }
        token = UUID()
        operation?.cancel()
        progress = nil
        message = "Canceling…"
    }

    func manual(_ source: URL) {
        guard !busy, !pending else { present(); return }
        offer = nil
        present()
        prepare(now: false, source: source)
    }

    func cancelInstall() {
        staged = nil
        message = ""
    }

    func choose(now: Bool) {
        guard !busy, pending || (Self.publicChannel && offer != nil) else { return }
        if now && ViewerSessions.shared.inUse {
            message = "Disconnect active sessions before restarting, or install on restart."
            return
        }
        if pending { restart(); return }
        prepare(now: now, source: nil)
    }

    private func prepare(now: Bool, source: URL?) {
        let id = UUID()
        token = id
        busy = true
        progress = source == nil ? 0 : nil
        message = source == nil ? "Downloading the signed update…" : "Verifying the signed app…"
        operation = Task { [self] in
            defer { busy = false; operation = nil; progress = nil }
            do {
                let update: ReleaseImage
                if let source {
                    update = try await Task.detached(priority: .utility) { try ReleaseImage.manual(source) }.value
                } else if let offer {
                    let bytes = try await offer.download { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, self.token == id, let prior = self.progress else { return }
                            self.progress = max(prior, fraction)
                        }
                    }
                    try Task.checkCancellation()
                    progress = nil
                    message = "Verifying the signed update…"
                    update = try await Task.detached(priority: .utility) {
                        try ReleaseImage.prepare(bytes, for: offer)
                    }.value
                } else { return }
                try Task.checkCancellation()
                guard token == id else { return }
                staged = update
                message = ""
                if now { restart() }
            } catch {
                if Task.isCancelled { message = "Update canceled."; return }
                self.offer = nil
                message = error.localizedDescription
            }
        }
    }

    private func restart() {
        guard !ViewerSessions.shared.inUse else {
            message = "A session started. Quit after disconnecting to finish the update."
            return
        }
        dismiss()
        // terminate() runs a nested event loop until the delegate replies. Calling
        // it inside the main dispatch queue would block the async shutdown work.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                guard self.pending, !ViewerSessions.shared.inUse else { return }
                self.reopen = true
                NSApp.terminate(nil)
            }
        }
    }

    // Called only on normal termination, after sessions and remote helpers have stopped.
    func finish() async {
        operation?.cancel()
        await operation?.value
        guard let update = staged else { return }
        do {
            try await Task.detached { try update.install() }.value
        } catch {
            defaults.set("Update failed. " + error.localizedDescription, forKey: failure)
        }
        staged = nil
        if reopen {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            do { _ = try await NSWorkspace.shared.openApplication(at: ViewerUpdate.installed, configuration: config) }
            catch {
                let alert = NSAlert()
                alert.messageText = "Open TailRemote Client from Applications"
                alert.informativeText = "macOS could not reopen the viewer automatically."
                alert.runModal()
            }
        }
    }
}

struct UpdateBadge: View {
    @ObservedObject var center = UpdateCenter.shared
    var body: some View {
        if center.available {
            Button { center.present() } label: {
                HStack(spacing: 7) {
                    Image(systemName: center.pending ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .font(.title3)
                    Text(center.pending ? "Update ready" : "Update").fontWeight(.semibold)
                    Spacer()
                    if let release = center.offer { Text(release.version).font(.caption.monospacedDigit()) }
                }
                .padding(.horizontal, 10).frame(height: 34)
                .foregroundStyle(Color.accentColor)
                .background(Color.accentColor.opacity(0.13), in: Capsule())
                .contentShape(Capsule())
            }.buttonStyle(.plain)
        }
    }
}

private struct UpdateDialog: View {
    @ObservedObject var center: UpdateCenter
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 13) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(center.pending ? "Update ready" : center.offer == nil ? "Software Update" : "Update available")
                        .font(.title2.bold())
                    Text("TailRemote Client  " + GitHubRelease.installed + (center.offer.map { "  →  " + $0.version } ?? ""))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let release = center.offer {
                if !release.notes.isEmpty {
                    ScrollView {
                        Text(verbatim: release.summary).frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).lineSpacing(3)
                    }.frame(height: 116).padding(12)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                }
                HStack {
                    Link("Release notes on GitHub ↗", destination: release.page)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file))
                        .foregroundStyle(.secondary)
                }.font(.callout)
                Text(center.pending
                     ? "The signed update will install when you quit TailRemote Client. Reopen the app to use it."
                     : "Install Now quits and reopens TailRemote Client. Install on Restart waits until you quit the app.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if center.offer == nil, let staged = center.staged {
                Text("Signed build \(staged.version) is ready. Quit and reopen now, or close this panel to install on your next normal quit.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let progress = center.progress { ProgressView(value: progress) }
            if !center.message.isEmpty {
                HStack {
                    if center.busy { ProgressView().controlSize(.small) }
                    Text(verbatim: center.message).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button(center.pending || center.offer == nil ? "Close" : "Later") { center.dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if center.busy {
                    Button("Cancel") { center.cancelTransfer() }
                } else if center.offer != nil || center.pending {
                    if center.pending {
                        Button("Cancel Update") { center.cancelInstall() }
                    } else {
                        Button("Install on Restart") { center.choose(now: false) }
                    }
                    Button(center.pending ? "Quit and Reopen" : "Install Now") { center.choose(now: true) }
                        .buttonStyle(.borderedProminent)
                } else if !center.busy {
                    if UpdateCenter.publicChannel { Button("Check Again") { center.check() } }
                }
            }.controlSize(.large)
        }.padding(24).frame(width: 494)
    }
}
