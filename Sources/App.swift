import SwiftUI

// Use the property wrapper on command-line toolchains without SwiftUIMacros.
private typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor final class ViewerDelegate: NSObject, NSApplicationDelegate {
    let session = Session()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !HostWindows.shared.running
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        session.disconnect()
        let cleanup = session.cleanup
        guard cleanup != nil || HostWindows.shared.running else { return .terminateNow }
        Task {
            await HostWindows.shared.stop()
            await cleanup?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main enum ClientEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == AudioRecovery.argument {
            AudioRecovery.run(args)
            return
        }
        TailRemoteClient.main()
    }
}

struct TailRemoteClient: App {
    @NSApplicationDelegateAdaptor(ViewerDelegate.self) private var delegate
    @StateObject private var windows = HostWindows.shared
    var body: some Scene {
        Window("TailRemote Client", id: "viewer") {
            ViewerWindow(session: delegate.session)
        }
        .defaultSize(width: 880, height: 560)
        .windowResizability(.contentMinSize)
        MenuBarExtra("TailRemote Client", systemImage: "macwindow.on.rectangle",
                     isInserted: .constant(windows.running)) {
            WindowMenu(windows: windows)
        }
    }
}

private struct WindowMenu: View {
    @ObservedObject var windows: HostWindows
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(windows.status)
        Button("Show TailRemote Client") {
            NSApp.activate()
            openWindow(id: "viewer")
        }
        if windows.enabled { Button("Stop Managing Windows") { windows.setEnabled(false) } }
        if !windows.audioPeer.isEmpty { Button("Disable Grab Audio") { windows.allowAudio(from: "") } }
        Divider()
        Button("Quit TailRemote Client") { NSApp.terminate(nil) }
    }
}

private struct WindowSettings: View {
    @ObservedObject var windows: HostWindows
    @Environment(\.dismiss) private var dismiss
    @ViewState private var audioPeers = [FoundComputer]()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Window Management", systemImage: "macwindow.on.rectangle").font(.title2.bold())
            Text("Enable this on the remote Mac. When a viewer uses its TailRemote virtual display, movable windows follow it. The app restores their positions when the session returns to the original screen.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Move windows on this Mac", isOn: Binding(get: { windows.enabled }, set: windows.setEnabled))
            if windows.enabled {
                Label(windows.status, systemImage: windows.trusted ? "checkmark.circle" : "lock")
                if !windows.trusted {
                    Button("Allow Accessibility…") { windows.requestAccess() }
                }
            }
            Group {
                Divider()
                Picker("Allow Grab Audio from", selection: Binding(get: { windows.audioPeer }, set: windows.allowAudio)) {
                    Text("Nobody").tag("")
                    if !windows.audioPeer.isEmpty && !audioPeers.contains(where: { $0.id == windows.audioPeer }) {
                        Text((try? Endpoint(windows.audioPeer))?.url.host ?? "Saved viewer").tag(windows.audioPeer)
                    }
                    ForEach(audioPeers) { peer in
                        Text(verbatim: peer.name + " · " + (peer.tail?.url.host ?? "")).tag(peer.id)
                    }
                }
                .task {
                    let peers = await NetworkPeers.read()
                    audioPeers = peers.merged(with: []).filter { $0.tail != nil }
                }
                Text("During a session, this viewer can silence this Mac’s output and play sound on its own speakers. Releasing audio or disconnecting restores this Mac’s previous mute setting.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Open TailRemote Client at login", isOn: Binding(get: { windows.login }, set: windows.setLogin))
            if let error = windows.loginError { Text(error).foregroundStyle(.red) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 430)
    }
}

struct ViewerWindow: View {
    @ObservedObject var session: Session
    @AppStorage("computers") private var saved = Data()
    @ViewState private var selected: Int?
    @ViewState private var discovering = true
    @ViewState private var address = ""
    @ViewState private var name = ""
    @ViewState private var validation = ""
    @ViewState private var edit = false
    @ViewState private var saving: FoundComputer?
    @ViewState private var availabilityRefresh = 0
    @ViewState private var removing = false
    @ViewState private var hasPairings = false
    @ViewState private var forgetting = false
    @ViewState private var forgetError = false
    @ViewState private var windowSettings = false
    @FocusState private var focused: Bool

    private var computers: [Computer] {
        (try? JSONDecoder().decode([Computer].self, from: saved)) ?? []
    }
    private var current: Computer? { computers.first { $0.id == selected } }
    private var endpoint: Endpoint? { try? Endpoint(address) }

    var body: some View {
        Group {
            switch session.phase {
            case .idle:
                HStack(spacing: 0) {
                    sidebar.frame(width: 222)
                        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                            availabilityRefresh += 1
                        }
                    Divider()
                    if discovering {
                        DiscoveryView(saved: computers, refreshSaved: { availabilityRefresh += 1 },
                                      save: { saving = $0 }, connect: { device, secureOnly in
                            session.connect(device, tailscaleOnly: secureOnly)
                        })
                    } else if let current {
                        savedComputer(current)
                    } else { home }
                }
            case .connecting(let status):
                VStack(spacing: 20) {
                    ProgressView()
                    Text(status).font(.title3.weight(.medium))
                    Button("Cancel") { session.disconnect() }.keyboardShortcut(.cancelAction)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .pairing(let pair, let message):
                PairComputer(pair: pair, message: message, session: session)
            case .failed(let message):
                VStack(spacing: 16) {
                    Image(systemName: "display.trianglebadge.exclamationmark")
                        .font(.system(size: 44)).foregroundStyle(.orange)
                    Text("Couldn’t connect").font(.title2.bold())
                    Text(message).multilineTextAlignment(.center).frame(maxWidth: 390)
                    HStack {
                        Button("Back") { session.disconnect() }.keyboardShortcut(.cancelAction)
                        Button("Try Again") { session.retry() }.keyboardShortcut(.defaultAction)
                    }.controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .live:
                Desktop(session: session, size: session.dimensions) { capture in
                    AnyView(controls(fullScreen: capture != nil, capture: capture ?? .off))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                .onReceive(session.playback.$supportsGrab.removeDuplicates()) { _ in
                    DispatchQueue.main.async { session.surface?.stage?.resizeAudioControls() }
                }
            }
        }
        .frame(minWidth: session.phase == .live ? SessionTitleBar.minimumWidth : 720,
               minHeight: session.phase == .live ? 180 : 490)
        .onDisappear { session.disconnect() }
        .onChange(of: session.learnedProfile) { _, update in
            if let update, let original = session.target?.profile { learn(update, from: original) }
        }
        .sheet(isPresented: $edit) { editor }
        .sheet(item: $saving) { device in
            Editor(name: device.name, address: device.tail?.url.absoluteString ?? "",
                   local: device.direct?.url.absoluteString ?? "", editing: false) { label, link, local in
                saveComputer(label, link, local, original: nil)
                saving = nil
            }
        }
        .sheet(isPresented: $windowSettings) { WindowSettings(windows: HostWindows.shared) }
        .alert("Remove this computer?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                store(computers.filter { $0.id != selected })
                choose(nil)
            }
        } message: { Text("This removes the saved addresses from this Mac.") }
        .alert("Forget LAN pairings for \(current?.name ?? "this computer")?", isPresented: $forgetting) {
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                guard let destination = current?.pairingDestination else { return }
                do {
                    try LANPasscodes.local.forgetAll(for: destination)
                    hasPairings = false
                } catch { forgetError = true }
            }
        } message: {
            Text("This removes this computer’s encrypted LAN passcodes on all networks, including those shared with other entries for the same address. Your saved addresses stay in the sidebar.")
        }
        .alert("Couldn’t remove all LAN pairings.", isPresented: $forgetError) {
            Button("OK") {}
        }
    }

    private func controls(fullScreen: Bool, capture: CaptureMode.State = .off) -> some View {
        SessionToolbar(name: session.target?.name ?? "Remote Desktop",
                       dimensions: session.dimensions, kind: session.displayKind,
                       fullScreen: fullScreen, capture: capture,
                       route: session.isLAN ? .lan : .tailscale, readout: session.readout, playback: session.playback,
                       shortcuts: { session.surface?.stage?.toggleShortcuts() },
                       toggle: { session.surface?.stage?.toggleDisplay() },
                       disconnect: { session.disconnect() })
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "rectangle.connected.to.line.below")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 32, height: 32).background(.blue.gradient, in: RoundedRectangle(cornerRadius: 9))
                Text("TailRemote").font(.system(size: 17, weight: .semibold))
            }.padding(.horizontal, 6).padding(.bottom, 12)
            row("Discover", "network", active: discovering) { choose(nil); discovering = true }
            row("Quick Connect", "bolt.fill", active: !discovering && selected == nil) { choose(nil) }
            Text("Saved Computers").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary).padding(.leading, 9).padding(.top, 12)
            if computers.isEmpty {
                Text("Save a computer for faster access next time.")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 9)
            }
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(computers) { computer in
                        SavedComputerRow(computer: computer, active: selected == computer.id,
                                         refresh: availabilityRefresh, select: { choose(computer) }) {
                            guard session.phase == .idle else { return }
                            choose(computer)
                            session.connect(computer.destination())
                        }
                    }
                }
            }
            Divider()
            Button {
                choose(nil)
                edit = true
            } label: {
                Label("Add Computer", systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).padding(8).keyboardShortcut("n", modifiers: .command)
            Button { windowSettings = true } label: {
                Label("Window Management", systemImage: "macwindow.on.rectangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).padding(8)
        }
        .padding(.horizontal, 13).padding(.top, 22).padding(.bottom, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func row(_ text: String, _ symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(Color.accentColor)
                Text(text).lineLimit(1).fontWeight(active ? .medium : .regular)
                Spacer()
            }.padding(9).background(Color.accentColor.opacity(active ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func savedComputer(_ computer: Computer) -> some View {
        VStack(spacing: 14) {
            DisplayArt().scaleEffect(0.68).frame(height: 95)
            Text(verbatim: computer.name).font(.system(size: 25, weight: .semibold)).lineLimit(1)
            VStack(spacing: 0) {
                routeRow("Local network", "network", computer.lanAddress ?? "Detect automatically")
                if computer.tail != nil {
                    Divider().padding(.leading, 44)
                    routeRow("Tailscale", "lock.shield", computer.address)
                }
            }
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            Label(computer.tail == nil ? "Local network only" : "Automatic · Trusted LAN first, then Tailscale",
                  systemImage: computer.tail == nil ? "network" : "arrow.triangle.swap")
                .font(.callout).foregroundStyle(.secondary)
            Button { connect() } label: {
                Label("Connect", systemImage: "arrow.right.circle.fill")
                    .fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 27)
            }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            HStack(spacing: 18) {
                Button { edit = true } label: { Label("Edit Computer", systemImage: "pencil") }
                Menu {
                    if computer.tail != nil {
                        Button("Use Tailscale Only") { connect(tailscaleOnly: true) }
                    }
                    Button("Pair with LAN…") { connect(tailscaleOnly: false, pairLAN: true) }
                    if hasPairings {
                        Button("Forget LAN Pairings…", role: .destructive) { forgetting = true }
                    }
                    Divider()
                    Button("Remove Computer…", role: .destructive) { removing = true }
                } label: { Label("Options", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
            }.buttonStyle(.borderless)
        }
        .frame(maxWidth: 410).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .task(id: computer) {
            hasPairings = computer.pairingDestination.flatMap {
                try? LANPasscodes.local.records(for: $0).isEmpty == false
            } ?? false
            // Upgrade old single-address entries in place, without connecting a viewer.
            guard computer.fingerprint == nil, let tail = computer.tail,
                  let host = try? await Signaling(endpoint: tail).status(timeout: 4),
                  let (updated, _) = computer.verified(with: host),
                  !Task.isCancelled, !edit, current == computer else { return }
            learn(updated, from: computer)
        }
    }

    private func routeRow(_ label: String, _ icon: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(Color.accentColor).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(label).fontWeight(.medium)
                Text(verbatim: value).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(value)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 12).padding(.vertical, 10)
    }

    private func learn(_ update: Computer, from original: Computer) {
        var list = computers
        guard update != original, let index = list.firstIndex(of: original) else { return }
        list[index] = update
        store(list)
    }

    private var home: some View {
        VStack(spacing: 0) {
            DisplayArt().padding(.bottom, 17)
            Text("Connect to a computer")
                .font(.system(size: 25, weight: .semibold)).lineLimit(1)
            Text("Use the TailRemote link from another computer on Tailscale.")
                .foregroundStyle(.secondary).padding(.top, 7).multilineTextAlignment(.center)
            HStack(spacing: 9) {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField("computer.example.ts.net", text: $address)
                    .textFieldStyle(.plain).focused($focused).onSubmit(connect)
                    .accessibilityLabel("TailRemote address")
                    .onChange(of: address) { validation = "" }
                Button {
                    if let text = NSPasteboard.general.string(forType: .string) { address = text }
                } label: { Image(systemName: "doc.on.clipboard") }
                    .buttonStyle(.borderless).help("Paste address")
            }.padding(12)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(focused ? Color.accentColor : .gray.opacity(0.4)))
                .padding(.top, 26)
            .onAppear { focused = current == nil }
            if !validation.isEmpty {
                Text(validation).foregroundStyle(.red).font(.callout).padding(.top, 8)
            }
            Button(action: connect) {
                HStack { Text("Connect").fontWeight(.semibold); Image(systemName: "arrow.right") }
                    .frame(maxWidth: .infinity, minHeight: 27)
            }.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 12)
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if endpoint != nil {
                Button("Use Tailscale Only") { connect(tailscaleOnly: true) }
                    .buttonStyle(.borderless).padding(.top, 10)
            }
            HStack(spacing: 20) {
                Button {
                    name = endpoint?.url.host?.components(separatedBy: ".").first ?? ""
                    edit = true
                } label: {
                    Label("Save Computer", systemImage: "bookmark")
                }
            }.buttonStyle(.borderless).padding(.top, 18)
        }
        .frame(maxWidth: 394).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var editor: some View {
        Editor(name: name, address: address, local: current?.lanAddress ?? "", editing: current != nil) { label, link, local in
            saveComputer(label, link, local, original: current)
            edit = false
        }
    }

    private func saveComputer(_ label: String, _ link: String, _ local: String?, original: Computer?) {
        var list = computers
        let id = original?.id ?? ((list.map(\.id).max() ?? 0) + 1)
        let base = original ?? Computer(id: id, name: label, address: link)
        let computer = base.edited(name: label, address: link, local: local)
        if original == nil, let existing = list.first(where: { $0.sameEntry(as: computer) }) {
            choose(existing)
            return
        }
        list.removeAll { $0.id == id }
        list.append(computer)
        store(list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        choose(computer)
    }

    private func store(_ computers: [Computer]) {
        if let data = try? JSONEncoder().encode(computers) { saved = data }
    }
    private func choose(_ computer: Computer?) {
        discovering = false
        selected = computer?.id
        address = computer?.address ?? ""
        name = computer?.name ?? ""
        validation = ""
        focused = computer == nil
    }
    private func connect() { connect(tailscaleOnly: false) }
    private func connect(tailscaleOnly: Bool, pairLAN: Bool = false) {
        if let current {
            session.connect(current.destination(), tailscaleOnly: tailscaleOnly, pairLAN: pairLAN)
            return
        }
        do {
            let target = try Endpoint(address)
            focused = false
            let computer = FoundComputer(name: target.url.host ?? "Remote Desktop",
                system: "", tail: target, direct: nil, nearby: false)
            session.connect(computer, tailscaleOnly: tailscaleOnly, pairLAN: pairLAN)
        } catch { validation = error.localizedDescription }
    }
}

private struct SavedComputerRow: View {
    let computer: Computer
    let active: Bool
    let refresh: Int
    let select, connect: () -> Void
    @ViewState private var availability = ComputerAvailability.checking

    private struct Check: Equatable {
        let computer: Computer
        let refresh: Int
    }

    var body: some View {
        Button(action: select) {
            HStack(spacing: 9) {
                Image(systemName: "desktopcomputer").frame(width: 18).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: computer.name).lineLimit(1).truncationMode(.middle)
                        .fontWeight(active ? .semibold : .medium)
                    HStack(spacing: 5) {
                        Circle().fill(availability.online ? Color.green : .gray).frame(width: 7, height: 7)
                        Text(verbatim: availability.rawValue).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(Color.accentColor.opacity(active ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { connect() })
        .help("\(availability.description) · Double-click to connect to \(computer.name)")
        .accessibilityLabel(Text(verbatim: computer.name))
        .accessibilityValue(Text(verbatim: availability.description))
        .accessibilityAction(named: "Connect", connect)
        .onChange(of: computer) { availability = .checking }
        .task(id: Check(computer: computer, refresh: refresh)) {
            while !Task.isCancelled {
                let result = await computer.availability()
                guard !Task.isCancelled else { return }
                availability = result
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
            }
        }
    }
}

private struct Editor: View {
    @ViewState var name: String
    @ViewState var address: String
    @ViewState var local: String
    let editing: Bool
    let save: (String, String, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editing ? "Edit Computer" : "Save Computer").font(.title2.bold())
            TextField("Computer name", text: $name)
            VStack(alignment: .leading, spacing: 6) {
                Label("Tailscale", systemImage: "lock.shield").fontWeight(.medium)
                TextField("computer.example.ts.net", text: $address).accessibilityLabel("Tailscale address")
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("Local network", systemImage: "network").fontWeight(.medium)
                TextField("Detect automatically", text: $local).accessibilityLabel("LAN address")
                Text("Leave blank to detect changes automatically. Enter a private IPv4 address to use a specific listener. The default port is 7444.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        let lan = try Computer.localURL(local)
                        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty || lan != nil else { throw ViewerError("Enter a Tailscale or LAN address.") }
                        let link = text.isEmpty ? "" : try Endpoint(text).url.absoluteString
                        save(name.trimmingCharacters(in: .whitespacesAndNewlines), link, lan)
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.textFieldStyle(.roundedBorder).controlSize(.large).padding(24).frame(width: 410)
    }
}

private struct DiscoveryView: View {
    let saved: [Computer]
    let refreshSaved: () -> Void
    let save: (FoundComputer) -> Void
    let connect: (FoundComputer, Bool) -> Void
    @StateObject private var discovery = Discovery()
    @ViewState private var search = ""

    private func profile(_ device: FoundComputer) -> Computer? {
        saved.first { $0.matches(device) }
    }

    private func label(_ device: FoundComputer) -> String {
        if let match = profile(device) { return match.name }
        return device.name.isEmpty ? (device.tail?.url.host ?? "Computer") : device.name
    }

    private var matches: [FoundComputer] {
        discovery.computers.filter { item in
            search.isEmpty || [label(item), item.name, item.system, item.tail?.url.host ?? "", item.route]
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Discover").font(.system(size: 24, weight: .semibold))
                Spacer()
                if discovery.loading { ProgressView().controlSize(.small) }
                Button {
                    refreshSaved()
                    Task { await discovery.refresh() }
                } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(discovery.loading)
                    .help("Refresh computers").accessibilityLabel("Refresh computers")
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a computer", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
            }
            .padding(9).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            if !discovery.warning.isEmpty { Text(discovery.warning).font(.callout).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    let hosts = matches
                    if !hosts.isEmpty {
                        heading("TailRemote", count: hosts.count)
                        ForEach(hosts) { device in deviceRow(device) }
                    } else if !discovery.loading {
                        ContentUnavailableView(search.isEmpty ? "No computers found" : "No matching computers",
                            systemImage: "network", description: Text(search.isEmpty ?
                                "Start TailRemote on another computer or use Quick Connect." : "Try a different name."))
                    }
                }
            }
            Divider()
            Label("Paired computers use your trusted LAN first.", systemImage: "checkmark.shield")
                .foregroundStyle(.secondary).font(.callout)
        }
        .padding(24).background(Color(nsColor: .controlBackgroundColor))
        .task { await discovery.run() }
    }

    private func heading(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(.headline)
            Text("\(count)").foregroundStyle(.secondary).font(.callout.monospacedDigit())
        }.padding(.bottom, 3)
    }

    private func deviceRow(_ item: FoundComputer) -> some View {
        let system = item.system.lowercased()
        let icon = system.contains("ios") ? "iphone" : system.contains("android") ? "smartphone" :
            system.contains("mac") ? "laptopcomputer" : "desktopcomputer"
        let device = FoundComputer(name: label(item), system: item.system, tail: item.tail, direct: item.direct,
            nearby: item.nearby, profile: profile(item))
        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 20)).frame(width: 32)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: device.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Circle().fill(item.nearby ? Color.green : .blue).frame(width: 6, height: 6)
                        Text([item.system, item.route].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 12).padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { connect(device, false) }
            .help("Double-click to connect to \(device.name)")
            Button("Connect") { connect(device, false) }
                .help("Connect to \(device.name)")
            Menu {
                Button("Save as Computer…") { save(device) }
                if device.tail != nil {
                    Button("Use Tailscale Only") { connect(device, true) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Connection options for \(device.name)")
        }
        .padding(.trailing, 12)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PairComputer: View {
    let pair: LANPair
    let message: String
    @ObservedObject var session: Session
    @ViewState private var passcode = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Image(systemName: "network.badge.shield.half.filled").font(.largeTitle).foregroundStyle(Color.accentColor)
            Text("Pair with " + (session.target?.name ?? "this computer")).font(.title2.bold()).lineLimit(2)
            Text(verbatim: pair.address.url.absoluteString).font(.body.monospaced()).foregroundStyle(.secondary)
            Text("Enter the Direct Network passcode from TailRemote on the other computer. Only pair on a trusted LAN. HTTP exposes the passcode and clipboard to anyone monitoring this connection.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Direct Network passcode", text: $passcode).textFieldStyle(.roundedBorder)
                .controlSize(.large).focused($focused).onAppear { focused = true }
            Text(pair.networkID == nil ? "This network has no recognizable gateway. Use the passcode once." :
                    "This Mac encrypts the LAN passcode locally with its Secure Enclave. The pairing applies only to this network.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { session.disconnect() }.keyboardShortcut(.cancelAction)
                Spacer()
                if pair.tail != nil { Button("Use Tailscale") { session.retry(tailscaleOnly: true) } }
                Button(pair.networkID == nil ? "Connect" : "Pair & Connect") {
                    session.pair(pair, code: passcode.trimmingCharacters(in: .whitespacesAndNewlines))
                    passcode = ""
                }.keyboardShortcut(.defaultAction).disabled(passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.frame(maxWidth: 430).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
