import TailRoveCore
import SwiftUI
import UniformTypeIdentifiers

private struct RoutingOptions: View {
    @Binding var options: ViewerOptions
    var body: some View {
        Picker("Connection", selection: $options.policy) {
            ForEach(ConnectionPolicy.allCases, id: \.self) { Text($0.rawValue) }
        }
        switch options.policy {
        case .automatic:
            Text("Paired LAN connections use HTTP for setup and clipboard transfers. Only pair on a trusted network.")
                .foregroundStyle(.secondary)
        case .encrypted:
            Text("Use Tailscale HTTPS for setup and clipboard transfers. WebRTC can use a direct media path.")
                .foregroundStyle(.secondary)
        case .tail:
            Text("Use Tailscale for setup, clipboard and media. Connection fails if Tailscale is unavailable.")
                .foregroundStyle(.secondary)
        }
        Toggle("Reconnect after interruptions", isOn: $options.reconnect)
    }
}

private struct VideoOptions: View {
    @Binding var options: ViewerOptions
    var body: some View {
        Picker("Streaming", selection: $options.videoProfile) {
            ForEach(VideoProfile.allCases, id: \.self) { Text($0.rawValue) }
        }
        if options.videoProfile == .custom {
            Picker("Target FPS", selection: $options.customFPS) {
                ForEach(StreamTarget.rates, id: \.self) { Text("\($0) FPS") }
            }
            Stepper("Bitrate cap · \(options.bitrateCap) Mbps", value: $options.bitrateCap, in: 1...50)
        } else {
            Text(options.videoProfile == .automatic ?
                 "Match the monitor up to 120 FPS. Adapt to network and decoder load. Multiple displays start at up to 60 FPS each." :
                 options.target(local: 60, remote: nil, multiple: false).label + " per stream")
                .foregroundStyle(.secondary)
        }
        Toggle("Reduce bandwidth when viewers are hidden", isOn: $options.backgroundVideo)
        Picker("Virtual display refresh rate", selection: $options.virtualHz) {
            Text("Match local monitor").tag(0)
            Text("60 Hz").tag(60)
            Text("120 Hz").tag(120)
        }
        Picker("Codec", selection: $options.codec) {
            ForEach(VideoCodec.allCases, id: \.self) { Text($0.rawValue) }
        }
        Text("Automatic prefers hardware HEVC on compatible hosts. H.264 remains available if setup fails.")
            .foregroundStyle(.secondary)
        Toggle("Use HDR on compatible displays", isOn: $options.allowHDR)
            .disabled(options.codec == .h264)
            .help("Requests 10-bit HEVC when both displays support HDR. Reconnect to apply.")
        Picker("Playback", selection: $options.mode) {
            ForEach(PlaybackMode.allCases, id: \.self) { Text($0.rawValue) }
        }.pickerStyle(.segmented)
        Text(options.mode.detail).foregroundStyle(.secondary)
        Toggle("Match display size in full screen", isOn: $options.matchDisplay)
    }
}

private struct ClipboardOptions: View {
    @Binding var options: ViewerOptions
    var body: some View {
        Toggle("Paste local clipboard on the remote Mac", isOn: $options.clipboardToRemote)
        Toggle("Copy remote clipboard to this Mac", isOn: $options.clipboardFromRemote)
        Toggle("Include formatting when pasting text", isOn: $options.richPaste)
            .disabled(!options.clipboardToRemote)
        Toggle("Require HTTPS for clipboard and file requests", isOn: $options.secureTransfers)
        if options.secureTransfers {
            Text("Keep direct video. Transfers stop if Tailscale cannot verify this session. LAN pairing and setup still use HTTP.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Allow file and image transfers with confirmation", isOn: $options.fileTransfers)
        if options.fileTransfers {
            Text("Drop files and folders onto the viewer. Use ⌘C in remote Finder to download files. For images or files, press ⌘V to send and again to paste. Without HTTPS, LAN transfers use unencrypted HTTP. Remote Finder exports up to 16 nonempty files per copy.")
                .foregroundStyle(.secondary)
        }
        Text("Disable both directions to keep clipboards separate. Remote copy and paste shortcuts still work.")
            .foregroundStyle(.secondary)
    }
}

enum SettingsPage: String, CaseIterable {
    case general = "General", connections = "Connections", display = "Display"
    case access = "Access", input = "Input", audio = "Audio", privacy = "Privacy"

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .connections: "network"
        case .display: "display"
        case .input: "keyboard"
        case .access: "person.badge.key"
        case .audio: "headphones"
        case .privacy: "hand.raised"
        }
    }
}

// Keep a single, opaque header mounted while the form changes underneath it.
// The selection tint follows the system accent in both appearances.
struct SettingsHeader: View {
    @Binding var selection: SettingsPage
    @FocusState private var focus: SettingsPage?
    @ViewState private var hover: SettingsPage?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SettingsPage.allCases, id: \.self) { page in
                let selected = selection == page
                Button { selection = page } label: {
                    VStack(spacing: 4) {
                        Image(systemName: page.symbol).font(.system(size: 19)).frame(height: 22)
                        Text(page.rawValue).font(.system(size: 11, weight: .medium))
                    }
                    .frame(width: 80, height: 52)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selected ? Color.accentColor.opacity(0.14)
                                  : Color.primary.opacity(hover == page ? 0.06 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focus, equals: page)
                .accessibilityLabel(page.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { inside in
                    if inside { hover = page } else if hover == page { hover = nil }
                }
                .onMoveCommand { direction in
                    guard direction == .left || direction == .right,
                          let index = SettingsPage.allCases.firstIndex(of: page) else { return }
                    let next = index + (direction == .right ? 1 : -1)
                    guard SettingsPage.allCases.indices.contains(next) else { return }
                    selection = SettingsPage.allCases[next]
                    focus = selection
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor))
        .transaction { $0.animation = nil }
    }
}

struct ViewerSettings: View {
    @ObservedObject var windows: HostWindows
    @ViewState private var options = ViewerOptions.read()
    @ViewState private var repair = ViewerOptions.needsReview()
    @AppStorage("localSpaceGestures") private var localGestures = false
    @AppStorage("reverseSpaceSwipes") private var reverseSpaces = false
    @AppStorage("literalF20") private var literalF20 = false
    @AppStorage("showViewerMenu") private var menu = false
    @AppStorage("computers") private var saved = Data()
    @AppStorage(LibraryOrder.key) private var order = Data()
    @ObservedObject private var visibility = ViewerVisibility.shared
    @AppStorage("captureShortcut") private var capture = ShortcutChoice.grabG.rawValue
    @AppStorage("fullShortcut") private var full = ShortcutChoice.fullF.rawValue
    @AppStorage("settingsPage") private var page = SettingsPage.general
    private func permission(_ key: WritableKeyPath<CompanionPermissions, Bool>) -> Binding<Bool> {
        Binding(get: { windows.viewer[keyPath: key] }, set: { value in
            var next = windows.viewer
            next[keyPath: key] = value
            if !next.audio { next.group = false }
            windows.authorize(next)
        })
    }
    @ViewState private var audioPeers = [FoundComputer]()
    @ViewState private var networks = false
    @ObservedObject private var updates = UpdateCenter.shared
    @AppStorage(UpdateCenter.automaticKey) private var automaticUpdates = true

    private func installUpdate() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = "Verify and Stage"
        picker.message = "Choose a newer TailRove signed with the same identity. Changes take effect after relaunch."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        updates.manual(url)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsHeader(selection: $page)
            Divider()
            Form {
                if repair {
                    Section("Review privacy settings") {
                        Text("Unreadable defaults. Automatic LAN login and clipboard sharing are paused.")
                        Button("Keep a backup and apply safe defaults") {
                            ViewerOptions.repair()
                            options = ViewerOptions.read()
                            repair = ViewerOptions.needsReview()
                        }
                    }
                } else { content }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .transaction { $0.animation = nil }
        }
        .frame(width: 646, height: 560)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .navigationTitle("Settings")
        .onChange(of: options) { _, value in value.save() }
        .sheet(isPresented: $networks) { TrustedNetworks(saved: saved) }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .general:
            Section("TailRove") {
                Toggle("Show saved computers in the menu bar", isOn: $menu)
                Toggle("Open at login", isOn: Binding(get: { windows.login }, set: { windows.setLogin($0) }))
                if let error = windows.loginError { Text(error).foregroundStyle(.red) }
                Button("Clear recent connections") {
                    var value = LibraryOrder.decode(order)
                    value.recent.removeAll()
                    if let data = try? JSONEncoder().encode(value) { order = data }
                }
            }
            Section("Software Update") {
                LabeledContent("Version", value: "\(GitHubRelease.installed) (\(ViewerUpdate.build))").monospacedDigit()
                if ReleaseVersion(GitHubRelease.installed)?.candidate != nil {
                    LabeledContent("Update channel", value: "Release candidate")
                }
                #if PUBLIC_RELEASE
                Toggle("Check GitHub for updates daily", isOn: $automaticUpdates)
                    .onChange(of: automaticUpdates) { _, enabled in if enabled { updates.checkIfDue() } }
                #else
                LabeledContent("Update channel", value: "Development · Signed local builds")
                #endif
                HStack {
                    if UpdateCenter.publicChannel || updates.available {
                        Button(updates.available ? "View Update…" : "Check for Updates…") {
                            updates.present(manual: !updates.available)
                        }
                    }
                    Button("Install Signed Update…", action: installUpdate)
                        .disabled(updates.busy || updates.pending)
                }
            }
            Text("These defaults apply to new sessions. Saved computers can override them in Computer Settings.")
                .foregroundStyle(.secondary)
        case .connections:
            Section("Computers with Tailscale") { RoutingOptions(options: $options) }
            Button("Manage Trusted Networks…") { networks = true }
        case .display:
            Section("Video") { VideoOptions(options: $options) }
        case .access:
            Section("Remote Access on this Mac") {
                Picker("Approved viewer", selection: Binding(get: { windows.viewer.peer }, set: { windows.authorize(.init(peer: $0)) })) {
                    Text("Nobody").tag("")
                    if !windows.viewer.peer.isEmpty && !audioPeers.contains(where: { $0.id == windows.viewer.peer }) {
                        Text((try? Endpoint(windows.viewer.peer))?.url.host ?? "Saved viewer").tag(windows.viewer.peer)
                    }
                    ForEach(audioPeers) { peer in
                        Text(verbatim: peer.name + " · " + (peer.tail?.url.host ?? "")).tag(peer.id)
                    }
                }
                .task {
                    let peers = await NetworkPeers.read()
                    guard !Task.isCancelled else { return }
                    audioPeers = peers.merged(with: []).filter { $0.tail != nil }
                }
                if !windows.viewer.peer.isEmpty {
                    Toggle("Share screen positions", isOn: permission(\.layout))
                    Toggle("Allow workspace restore and cross-display dragging", isOn: permission(\.windows))
                    Toggle("Allow Grab Audio", isOn: permission(\.audio))
                    if windows.viewer.audio {
                        Toggle("Allow Grab Audio across multiple displays", isOn: permission(\.group))
                    }
                    Text("Requires Tailscale and an active session. Grab Audio temporarily silences this Mac. Changing permissions ends any current handoff.").foregroundStyle(.secondary)
                }
            }
            Section("Window Management") {
                Toggle("Move windows on this Mac", isOn: Binding(get: { windows.enabled }, set: { windows.setEnabled($0) }))
                Text("When another Mac uses a virtual display here, move windows to it. Restore their positions when the session returns to the original display. Workspace restore and dragging also require this setting and Accessibility access.")
                    .foregroundStyle(.secondary)
                if windows.enabled {
                    Label(windows.status, systemImage: windows.trusted ? "checkmark.circle" : "lock")
                    if !windows.trusted {
                        Button("Allow Accessibility…") { windows.requestAccess() }
                    }
                }
            }
        case .input:
            Section("Shortcuts") {
                ViewerShortcutRow()
                Picker("Capture or release shortcuts", selection: $capture) {
                    ForEach(ShortcutChoice.captureChoices, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice.rawValue)
                            .disabled(visibility.shortcut?.matches(choice.code, flags: [.control, .option, .shift]) == true)
                    }
                }
                Picker("Toggle full screen", selection: $full) {
                    ForEach(ShortcutChoice.fullChoices, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice.rawValue)
                            .disabled(visibility.shortcut?.matches(choice.code, flags: [.control, .command]) == true)
                    }
                }
                Picker("F20 during capture", selection: $literalF20) {
                    Text("Hyper (⌃⌥⇧⌘)").tag(false)
                    Text("Send F20").tag(true)
                }.help("Applies when you next start keyboard capture.")
                Text("Switch displays with ⌃⌘1–9. Use ⌃⌘0 for Automatic.").foregroundStyle(.secondary)
                Toggle("Resume capture on pointer entry", isOn: $options.resumeCapture)
                Text("Start capture with the keyboard button in the title bar or full-screen toolbar. Release capture before using the local full-screen shortcut.")
                    .foregroundStyle(.secondary)
            }
            Section("Mouse") {
                Toggle("Forward back and forward buttons", isOn: $options.extraButtons)
            }
            Section("Trackpad") {
                Toggle("Capture desktop swipes with keyboard shortcuts",
                       isOn: Binding(get: { !localGestures }, set: { localGestures = !$0 }))
                if !localGestures {
                    Toggle("Reverse horizontal swipes", isOn: $reverseSpaces)
                    Text("Swipe over a remote display to switch Spaces. Swipe up for Mission Control or down for App Exposé. Use the gestures enabled in macOS. Changes apply when you start capture again.")
                        .foregroundStyle(.secondary)
                }
            }
        case .audio:
            Section("Playback") {
                Text("Use the headphones in the viewer to grab audio. Use the speaker to mute playback. System volume stays local.")
                Text("Server-only connections support normal audio playback. Grab Audio requires the client on the remote Mac.")
                    .foregroundStyle(.secondary)
            }
            Text("To approve a viewer on this Mac, open Access.").foregroundStyle(.secondary)
        case .privacy:
            Section("Clipboard") { ClipboardOptions(options: $options) }
            Button("Manage Trusted Networks…") { networks = true }
        }
    }
}

struct ComputerSettings: View {
    let computer: Computer
    @Environment(\.dismiss) private var dismiss
    @ViewState private var initial: ViewerOptions
    @ViewState private var snapshot: Data?
    @ViewState private var conflict = false
    private var changed: Bool {
        snapshot != UserDefaults.standard.data(forKey: ViewerOptions.key(destination)) ||
            ViewerOptions.read(destination) != initial
    }
    @ViewState private var options: ViewerOptions
    @ViewState private var hardware = ""
    @ViewState private var wakeStatus = ""
    @ViewState private var hasWake = false
    @ViewState private var probing = false
    @AppStorage("computers") private var records = Data()
    private var stale: Bool { Computer.library(records)?.contains(computer) != true }
    private var destination: String { computer.pairingDestination ?? "" }

    init(computer: Computer) {
        self.computer = computer
        let value = ViewerOptions.read(computer.pairingDestination)
        _snapshot = ViewState(initialValue: UserDefaults.standard.data(forKey: ViewerOptions.key(computer.pairingDestination ?? "")))
        _initial = ViewState(initialValue: value)
        _options = ViewState(initialValue: value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(computer.name).font(.title2.bold()).padding(18)
            if stale || conflict { Text("Computer changed. Reopen its settings.").foregroundStyle(.red) }
            if ViewerOptions.needsReview(destination) {
                Text("Unreadable computer settings. Automatic LAN login and clipboard sharing are paused.")
                Button("Keep a backup and apply safe settings") {
                    guard !changed else { conflict = true; return }
                    ViewerOptions.repair(destination)
                    dismiss()
                }.disabled(stale)
                Button("Cancel") { dismiss() }
            } else {
                Form {
                    let labels = ViewerOptions.customizations(destination)
                    Text(labels.isEmpty ? "This computer uses all defaults." :
                         "Saved overrides — " + labels.joined(separator: ", ") + ". Other settings follow defaults.")
                        .foregroundStyle(.secondary)
                    Section("Connection") {
                        if computer.tail != nil { RoutingOptions(options: $options) }
                        else { Toggle("Reconnect after interruptions", isOn: $options.reconnect) }
                    }
                    Section("Display") { VideoOptions(options: $options) }
                    Section("Input and privacy") {
                        Toggle("Forward mouse back and forward buttons", isOn: $options.extraButtons)
                        Toggle("Resume capture on pointer entry", isOn: $options.resumeCapture)
                        ClipboardOptions(options: $options)
                    }
                    Section("Wake-on-LAN") {
                        Text("Save the wired adapter address while the computer is online. Wake requests stay on this network.")
                            .foregroundStyle(.secondary)
                        if computer.tail == nil {
                            TextField("Hardware address", text: $hardware).textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Button(computer.tail == nil ? "Save Wake Address" : "Learn Wake Address") {
                                Task { await learn() }
                            }.disabled(probing)
                            if hasWake {
                                Button("Forget Wake Address") {
                                    UserDefaults.standard.removeObject(forKey: WakeTarget.key(destination))
                                    hasWake = false
                                    wakeStatus = ""
                                }
                            }
                        }
                        if !wakeStatus.isEmpty { Text(wakeStatus).font(.callout) }
                    }
                }.formStyle(.grouped).disabled(stale)
                HStack {
                    Button("Use Defaults") {
                        guard !changed else { conflict = true; return }
                        UserDefaults.standard.removeObject(forKey: ViewerOptions.key(destination))
                        UserDefaults.standard.removeObject(forKey: MonitorOptions.key(destination))
                        dismiss()
                    }.disabled(stale)
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        guard !changed else { conflict = true; return }
                        options.save(destination, since: initial)
                        dismiss()
                    }.keyboardShortcut(.defaultAction).disabled(stale)
                }.padding(16)
            }
        }.frame(width: 510, height: 550)
        .onAppear { hasWake = UserDefaults.standard.data(forKey: WakeTarget.key(destination)) != nil }
    }

    private func learn() async {
        probing = true
        defer { probing = false }
        var address = computer.localListener()
        var mac = hardware
        if let endpoint = computer.tail {
            guard let host = await Signaling.discoveryStatus(endpoint),
                  let (_, lan) = computer.verified(with: host),
                  let value = host.lan?.first(where: { $0.ip == lan.ip })?.mac else {
                wakeStatus = "Connect this Mac and the host to the same local network."
                return
            }
            address = lan
            mac = value
        }
        guard let address, let pair = await LANPair.resolve(address, tail: computer.tail),
              let target = WakeTarget.make(hardware: mac, pair: pair),
              let data = try? JSONEncoder().encode(target) else {
            wakeStatus = "Check the hardware address and local network."
            return
        }
        guard !stale else { return }
        UserDefaults.standard.set(data, forKey: WakeTarget.key(destination))
        hasWake = true
        wakeStatus = "Wake address saved. Use Options → Wake on LAN."
    }
}

private struct TrustedNetworks: View {
    let saved: Data
    @Environment(\.dismiss) private var dismiss
    @ViewState private var records = [URL]()
    @ViewState private var labels = [URL: String]()
    @ViewState private var removing: URL?
    @ViewState private var error = ""
    var body: some View {
        VStack(alignment: .leading) {
            Text("Trusted Networks").font(.title2.bold())
            Text("Each pairing applies to one computer on one network. Forgetting it affects every alias.").foregroundStyle(.secondary)
            List(records, id: \.self) { record in
                HStack {
                    VStack(alignment: .leading) {
                        Text(labels[record] ?? "Previously paired computer")
                        Text("Pairing " + String(record.deletingPathExtension().pathExtension.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Forget…") { removing = record }
                }
            }.overlay { if records.isEmpty { Text("No saved pairings").foregroundStyle(.secondary) } }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 450, height: 340)
        .task { await load() }
        .alert("Forget this network pairing?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { record in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                do { try LANPasscodes.local.removeRecord(record); records.removeAll { $0 == record } }
                catch { self.error = "Could not remove the pairing." }
            }
        }
    }

    private func load() async {
        do {
            let store = LANPasscodes.local
            records = try store.allRecords()
            for computer in (try? JSONDecoder().decode([Computer].self, from: saved)) ?? [] {
                guard let destination = computer.pairingDestination else { continue }
                var current: URL?
                if let address = computer.localListener(), let pair = await LANPair.resolve(address, tail: computer.tail) {
                    current = store.recordURL(pair)
                }
                for record in try store.records(for: destination) {
                    labels[record] = computer.name + (record == current ? " · Current network" : "")
                }
            }
        } catch { self.error = "Could not read saved pairings." }
    }
}
