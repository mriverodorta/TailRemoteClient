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
        Picker("Codec", selection: $options.codec) {
            ForEach(VideoCodec.allCases, id: \.self) { Text($0.rawValue) }
        }
        Text("Automatic prefers hardware HEVC on compatible hosts. H.264 remains available if setup fails.")
            .foregroundStyle(.secondary)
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
        Toggle("Paste local text on the remote Mac", isOn: $options.clipboardToRemote)
        Toggle("Copy remote text to this Mac", isOn: $options.clipboardFromRemote)
        Text("Disable both directions to keep clipboards separate. Remote copy and paste shortcuts still work.")
            .foregroundStyle(.secondary)
    }
}

struct ViewerSettings: View {
    @ObservedObject var windows: HostWindows
    @ViewState private var options = ViewerOptions.read()
    @AppStorage("showViewerMenu") private var menu = false
    @AppStorage("computers") private var saved = Data()
    @AppStorage(LibraryOrder.key) private var order = Data()
    @AppStorage("captureShortcut") private var capture = ShortcutChoice.grabG.rawValue
    @AppStorage("fullShortcut") private var full = ShortcutChoice.fullF.rawValue
    @ViewState private var hostSheet = false
    @ViewState private var networks = false
    @ViewState private var installing = false
    @ViewState private var updateMessage = ""

    private func installUpdate() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = "Verify and Install"
        picker.message = "Choose a newer TailRemote Client signed with the same identity. Changes take effect after relaunch."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        installing = true
        updateMessage = "Verifying the signed app…"
        Task {
            do {
                try await Task.detached { try ViewerUpdate.install(url) }.value
                updateMessage = "Installed. Quit and reopen TailRemote Client to use the new build."
            } catch { updateMessage = error.localizedDescription }
            installing = false
        }
    }

    var body: some View {
        TabView {
            Form {
                Section("TailRemote Client") {
                    Toggle("Show saved computers in the menu bar", isOn: $menu)
                    Toggle("Open at login", isOn: Binding(get: { windows.login }, set: windows.setLogin))
                    if let error = windows.loginError { Text(error).foregroundStyle(.red) }
                    Button("Clear recent connections") {
                        var value = LibraryOrder.decode(order)
                        value.recent.removeAll()
                        if let data = try? JSONEncoder().encode(value) { order = data }
                    }
                }
                Section("Private updates") {
                    Button("Install Signed Update…", action: installUpdate).disabled(installing)
                    if !updateMessage.isEmpty { Text(updateMessage).foregroundStyle(.secondary) }
                }
                Text("These defaults apply to new sessions. Saved computers can override them in Computer Settings.")
                    .foregroundStyle(.secondary)
            }.tabItem { Label("General", systemImage: "gearshape") }
            Form {
                Section("Computers with Tailscale") { RoutingOptions(options: $options) }
                Button("Manage Trusted Networks…") { networks = true }
            }.tabItem { Label("Connections", systemImage: "network") }
            Form {
                Section("Video") { VideoOptions(options: $options) }
                Button("Window Management…") { hostSheet = true }
            }.tabItem { Label("Display", systemImage: "display") }
            Form {
                Section("Shortcuts") {
                    Picker("Capture or release shortcuts", selection: $capture) {
                        ForEach(ShortcutChoice.captureChoices, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Picker("Toggle full screen", selection: $full) {
                        ForEach(ShortcutChoice.fullChoices, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Toggle("Resume capture on pointer entry", isOn: $options.resumeCapture)
                    Text("Capture always starts manually. When capture is active, release it before using the full-screen shortcut.")
                        .foregroundStyle(.secondary)
                }
            }.tabItem { Label("Input", systemImage: "keyboard") }
            Form {
                Section("Playback") {
                    Text("Use the headphones in the viewer to grab audio. Use the speaker to mute playback. System volume stays local.")
                    Text("Server-only connections support normal audio playback. Grab Audio requires the client on the remote Mac.")
                        .foregroundStyle(.secondary)
                }
                Section("On this Mac") {
                    LabeledContent("Allowed viewer", value: windows.audioPeer.isEmpty ? "Nobody" : "One computer")
                    Button("Configure Grab Audio…") { hostSheet = true }
                }
            }.tabItem { Label("Audio", systemImage: "headphones") }
            Form {
                Section("Clipboard") { ClipboardOptions(options: $options) }
                Button("Manage Trusted Networks…") { networks = true }
            }.tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .formStyle(.grouped).frame(width: 550, height: 415)
        .onChange(of: options) { _, value in value.save() }
        .sheet(isPresented: $hostSheet) { WindowSettings(windows: windows) }
        .sheet(isPresented: $networks) { TrustedNetworks(saved: saved) }
    }
}

struct ComputerSettings: View {
    let computer: Computer
    @Environment(\.dismiss) private var dismiss
    @ViewState private var options: ViewerOptions
    @ViewState private var hardware = ""
    @ViewState private var wakeStatus = ""
    @ViewState private var hasWake = false
    @ViewState private var probing = false
    private var destination: String { computer.pairingDestination ?? "" }

    init(computer: Computer) {
        self.computer = computer
        _options = ViewState(initialValue: ViewerOptions.read(computer.pairingDestination))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(computer.name).font(.title2.bold()).padding(18)
            Form {
                Section("Connection") {
                    if computer.tail != nil { RoutingOptions(options: $options) }
                    else { Toggle("Reconnect after interruptions", isOn: $options.reconnect) }
                }
                Section("Display") { VideoOptions(options: $options) }
                Section("Input and privacy") {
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
            }.formStyle(.grouped)
            HStack {
                Button("Use Defaults") {
                    UserDefaults.standard.removeObject(forKey: ViewerOptions.key(destination))
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { options.save(destination); dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(16)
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
