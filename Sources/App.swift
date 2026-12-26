import SwiftUI

// Use the property wrapper on command-line toolchains without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor final class ViewerDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .utility) { ViewerUpdate.didLaunch() }
        ViewerVisibility.shared.start()
        UpdateCenter.shared.start()
    }
    private var showMenu: Bool { UserDefaults.standard.bool(forKey: "showViewerMenu") }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !HostWindows.shared.running && !showMenu
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let cleanup = ViewerSessions.shared.stop()
        guard !cleanup.isEmpty || HostWindows.shared.running || UpdateCenter.shared.pending || UpdateCenter.shared.busy else { return .terminateNow }
        Task {
            await HostWindows.shared.stop()
            for task in cleanup { await task.value }
            await UpdateCenter.shared.finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

#if !VIEWER_TESTS
@main
#endif
enum ClientEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == ViewerUpdate.checkArgument {
            guard args.count == 3, ViewerUpdate.build > 0, Int(args[2]) == ViewerUpdate.build else { exit(1) }
            _ = Receiver.factory
            return
        }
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
    @AppStorage("showViewerMenu") private var showMenu = false
    var body: some Scene {
        WindowGroup("TailRemote Client", id: "viewer", for: UUID.self) { token in
            ViewerWindow(launchToken: token.wrappedValue)
        }
        .defaultSize(width: 880, height: 560)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .windowArrangement) {
                ViewerVisibilityCommand()
            }
            CommandGroup(after: .appInfo) {
                #if PUBLIC_RELEASE
                Button("Check for Updates…") { UpdateCenter.shared.present(manual: true) }
                #endif
                Divider()
                Link("Source Code", destination: GitHubRelease.source)
                if let license = Bundle.main.url(forResource: "LICENSE", withExtension: "txt") {
                    Button("License (AGPLv3)") { NSWorkspace.shared.open(license) }
                }
            }
        }
        Settings { ViewerSettings(windows: windows) }
        MenuBarExtra("TailRemote Client", systemImage: "macwindow.on.rectangle",
                     isInserted: .constant(windows.running || showMenu)) {
            WindowMenu(windows: windows)
        }
    }
}

private struct WindowMenu: View {
    @ObservedObject var windows: HostWindows
    @Environment(\.openWindow) private var openWindow
    @AppStorage("computers") private var saved = Data()
    @AppStorage(LibraryOrder.key) private var order = Data()
    var body: some View {
        if windows.running { Text(windows.status) }
        let computers = Computer.library(saved) ?? []
        if !computers.isEmpty {
            Section("Connect") {
                ForEach(LibraryOrder.decode(order).sorted(computers)) { computer in
                    Button(computer.name) {
                        let token = ViewerSessions.shared.prepare(computer)
                        NSApp.activate()
                        openWindow(id: "viewer", value: token)
                    }
                }
            }
        }
        ViewerVisibilityCommand()
        SettingsLink { Text("Settings…") }
        Button("Show TailRemote Client") {
            NSApp.activate()
            openWindow(id: "viewer")
        }
        if windows.enabled { Button("Stop Managing Windows") { windows.setEnabled(false) } }
        if windows.viewer.listening { Button("Revoke Viewer Access") { windows.authorize(.init(peer: "")) } }
        Divider()
        Button("Quit TailRemote Client") { NSApp.terminate(nil) }
    }
}

struct ViewerWindow: View {
    @StateObject private var session = Session()
    let launchToken: UUID?
    @AppStorage(LibraryOrder.key) private var order = Data()
    @Environment(\.openWindow) private var openWindow
    @ViewState private var configuring: Computer?
    @ViewState private var original: Computer?
    @ViewState private var removal: Computer?
    @ViewState private var conflict = false
    @ViewState private var wakeMessage: String?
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
    @ViewState private var lanStatus = ""
    @ViewState private var peerInfo: TailPeer?
    @ViewState private var forgetting = false
    @ViewState private var forgetError = false
    @FocusState private var focused: Bool

    private var computers: [Computer] {
        Computer.library(saved) ?? []
    }
    private var current: Computer? { computers.first { $0.id == selected } }
    private var endpoint: Endpoint? { try? Endpoint(address) }

    var body: some View {
        Group {
            switch session.phase {
            case .idle:
                HStack(spacing: 0) {
                    sidebar.frame(width: 222)
                        .onReceive(NotificationCenter.default.publisher(for: DiscoveryChecks.pathChange)) { _ in
                            availabilityRefresh &+= 1
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                            availabilityRefresh += 1
                        }
                    Divider()
                    if Computer.library(saved) == nil {
                        ContentUnavailableView("Saved computers unavailable", systemImage: "exclamationmark.triangle",
                            description: Text("The saved list could not be read. The original data is still on this Mac."))
                    } else if discovering {
                        DiscoveryView(saved: computers, refreshSaved: { availabilityRefresh += 1 },
                                      save: { saving = $0 }, connect: { device, secureOnly in
                            session.connect(device, tailscaleOnly: secureOnly)
                        })
                    } else if let current {
                        savedComputer(current)
                    } else { home }
                }
            case .confirm(let choice):
                VStack(spacing: 16) {
                    Image(systemName: "display.2").font(.system(size: 40)).foregroundStyle(.orange)
                    Text(session.target?.name ?? "Remote computer").font(.title2.bold())
                    Text(choice.detail).multilineTextAlignment(.center).frame(maxWidth: 370)
                    HStack {
                        Button("Cancel") { session.disconnect() }.keyboardShortcut(.cancelAction)
                        Button(choice.rawValue) { session.approve() }.buttonStyle(.borderedProminent)
                    }.controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    DisclosureGroup("Preview Diagnostics") {
                        ReportPreview(text: session.failureReport.isEmpty ?
                            "TailRemote Client " + SessionReport.clientBuild + " · Connection unavailable" :
                            session.failureReport)
                    }.frame(maxWidth: 480)
                    Text(message).multilineTextAlignment(.center).frame(maxWidth: 390)
                    HStack {
                        Button("Back") { session.disconnect() }.keyboardShortcut(.cancelAction)
                        Button("Try Again") { session.retry() }.keyboardShortcut(.defaultAction)
                    }.controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .live:
                Desktop(session: session, size: session.dimensions) { fullScreen, capture in
                    AnyView(controls(fullScreen: fullScreen, capture: capture))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                .onReceive(session.playback.$supportsGrab.removeDuplicates()) { _ in
                    DispatchQueue.main.async { session.surface?.stage?.resizeAudioControls() }
                }
            }
        }
        .frame(minWidth: session.phase == .live ? SessionTitleBar.minimumWidth : 720,
               minHeight: session.phase == .live ? 180 : 490)
        .onAppear {
            ViewerSessions.shared.add(session)
            if let launchToken, let computer = ViewerSessions.shared.take(launchToken) {
                choose(computer)
                session.connect(computer.destination())
            }
        }
        .onChange(of: session.phase) { _, phase in
            guard phase == .live, let profile = session.target?.profile else { return }
            changeOrder { $0.visit(profile.id) }
        }
        .onDisappear { session.disconnect() }
        .sheet(item: $configuring) { computer in
            ComputerSettings(computer: computer)
        }
        .alert("Wake-on-LAN", isPresented: Binding(get: { wakeMessage != nil },
            set: { if !$0 { wakeMessage = nil } })) { Button("OK") { wakeMessage = nil } }
            message: { Text(wakeMessage ?? "") }
        .onChange(of: session.learnedProfile) { _, update in
            if let update, let original = session.target?.profile { learn(update, from: original) }
        }
        .sheet(isPresented: $edit) { editor }
        .sheet(item: $saving) { device in
            Editor(name: device.name, address: device.tail?.url.absoluteString ?? "",
                   local: device.direct?.url.absoluteString ?? "", editing: false) { label, link, local in
                try saveComputer(label, link, local, original: nil)
                saving = nil
            }
        }
        .alert("Remove this computer?", isPresented: $removing, presenting: removal) { item in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove(item, clear: false) }
            if ComputerLibrary.lastAlias(item, in: computers) {
                Button("Remove and Clear Preferences", role: .destructive) { remove(item, clear: true) }
            }
        } message: { item in
            Text("Remove \(item.name) from this Mac. Clearing preferences also removes audio settings and the wake address. LAN pairings stay in Trusted Networks.")
        }
        .alert("The computer changed in another window.", isPresented: $conflict) {
            Button("OK") {}
        }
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

    private func changeOrder(_ edit: (inout LibraryOrder) -> Void) {
        var value = LibraryOrder.decode(order)
        edit(&value)
        if let encoded = try? JSONEncoder().encode(value) { order = encoded }
    }

    private func favorite(_ id: Int) {
        changeOrder { value in
            if !value.favorites.insert(id).inserted { value.favorites.remove(id) }
        }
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
                    let ordering = LibraryOrder.decode(order)
                    ForEach(ordering.sorted(computers)) { computer in
                        SavedComputerRow(computer: computer, active: selected == computer.id,
                                         favorite: ordering.favorites.contains(computer.id),
                                         recent: ordering.recent.contains(computer.id),
                                         refresh: availabilityRefresh, select: { choose(computer) }) {
                            guard session.phase == .idle else { return }
                            choose(computer)
                            session.connect(computer.destination())
                        }
                        .contextMenu {
                            Button("Connect in New Window") {
                                openWindow(id: "viewer", value: ViewerSessions.shared.prepare(computer))
                            }
                            Button(ordering.favorites.contains(computer.id) ? "Remove from Favorites" : "Add to Favorites") {
                                favorite(computer.id)
                            }
                            Button("Computer Settings…") { choose(computer); configuring = computer }
                        }
                    }
                }
            }
            Divider()
            Button {
                choose(nil)
                original = nil; edit = true
            } label: {
                Label("Add Computer", systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).padding(8).keyboardShortcut("n", modifiers: [.command, .shift])
            if let notice = session.workspaceNotice {
                HStack(alignment: .top) {
                    Text(notice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button { session.workspaceNotice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss workspace notice")
                }.padding(8)
            }
            UpdateBadge()
            SettingsLink { Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading) }
                .buttonStyle(.plain).padding(8)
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
                routeRow(lanStatus.isEmpty ? "Local network" : lanStatus, "network", computer.lanAddress ?? "Detect automatically")
                if computer.tail != nil {
                    Divider().padding(.leading, 44)
                    routeRow("Tailscale", "lock.shield", computer.address)
                }
            }
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            Label(computer.tail == nil ? "Local network only" : ViewerOptions.read(computer.pairingDestination).policy.rawValue,
                  systemImage: computer.tail == nil ? "network" : "arrow.triangle.swap")
                .font(.callout).foregroundStyle(.secondary)
            if let info = peerInfo, !info.summary.isEmpty {
                Text(info.summary).font(.caption).foregroundStyle(.secondary)
            }
            Button { connect() } label: {
                Label("Connect", systemImage: "arrow.right.circle.fill")
                    .fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 27)
            }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            HStack(spacing: 18) {
                Button { original = computer; edit = true } label: { Label("Edit", systemImage: "pencil") }
                Button { configuring = computer } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                Menu {
                    if computer.tail != nil {
                        Button("Encrypt files and clipboard · Allow direct media") {
                            session.connect(computer.destination(), encrypted: true)
                        }
                        Button("Use Tailscale Only") { connect(tailscaleOnly: true) }
                        if let endpoint = computer.tail, let id = peerInfo?.wakeID {
                            Button("Wake via TailRemote") {
                                Task {
                                    do { wakeMessage = try await NetworkPeers.wake(endpoint, expected: id) }
                                    catch { wakeMessage = error.localizedDescription }
                                }
                            }
                        }
                    }
                    if let key = computer.pairingDestination, ViewerOptions.read(key).policy == .automatic || computer.tail == nil {
                        Button("Pair with LAN…") { connect(tailscaleOnly: false, pairLAN: true) }
                    }
                    if let key = computer.pairingDestination,
                       let data = UserDefaults.standard.data(forKey: WakeTarget.key(key)),
                       let target = try? JSONDecoder().decode(WakeTarget.self, from: data) {
                        Button("Wake on LAN") {
                            Task {
                                do { try await target.send(); wakeMessage = "Wake request sent. The computer may need a moment." }
                                catch { wakeMessage = error.localizedDescription }
                            }
                        }
                    }
                    Button(LibraryOrder.decode(order).favorites.contains(computer.id) ? "Remove from Favorites" : "Add to Favorites") {
                        favorite(computer.id)
                    }
                    if hasPairings {
                        Button("Forget LAN Pairings…", role: .destructive) { forgetting = true }
                    }
                    Divider()
                    Button("Remove Computer…", role: .destructive) { removal = computer; removing = true }
                } label: { Label("Options", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
            }.buttonStyle(.borderless)
        }
        .frame(maxWidth: 410).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .task(id: computer) {
            lanStatus = ""
            peerInfo = nil
            while !Task.isCancelled {
                let state = await computer.availability()
                guard !Task.isCancelled else { return }
                let text = await computer.lanDetail(state)
                guard !Task.isCancelled else { return }
                lanStatus = text
                if let endpoint = computer.tail {
                    let info = await DiscoveryChecks.shared.directory().metadata(endpoint)
                    guard !Task.isCancelled else { return }
                    peerInfo = info
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        .task(id: computer) {
            hasPairings = computer.pairingDestination.flatMap {
                try? LANPasscodes.local.records(for: $0).isEmpty == false
            } ?? false
            // Upgrade old single-address entries in place, without connecting a viewer.
            guard computer.fingerprint == nil, let tail = computer.tail,
                  let host = await DiscoveryChecks.shared.status(tail),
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
        guard var list = Computer.library(UserDefaults.standard.data(forKey: "computers") ?? Data()),
              update != original, let index = list.firstIndex(of: original) else { return }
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
                    original = nil; edit = true
                } label: {
                    Label("Save Computer", systemImage: "bookmark")
                }
            }.buttonStyle(.borderless).padding(.top, 18)
        }
        .frame(maxWidth: 394).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var editor: some View {
        Editor(profile: original, draftName: name, draftAddress: address) { label, link, local in
            try saveComputer(label, link, local, original: original)
            edit = false
        }
    }

    private func saveComputer(_ label: String, _ link: String, _ local: String?, original: Computer?) throws {
        guard var list = Computer.library(UserDefaults.standard.data(forKey: "computers") ?? Data()) else {
            throw ViewerError("The computer library is unavailable.")
        }
        if let original { try ComputerLibrary.validate(original, in: list) }
        let id = try original?.id ?? ComputerLibrary.reserveID(list)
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

    private func remove(_ computer: Computer, clear: Bool) {
        let data = UserDefaults.standard.data(forKey: "computers") ?? Data()
        guard let list = Computer.library(data),
              let updated = try? ComputerLibrary.removing(computer, from: list, clear: clear) else {
            conflict = true
            return
        }
        changeOrder { $0.remove(computer.id) }
        store(updated)
        choose(nil)
    }

    private func store(_ computers: [Computer]) {
        guard Computer.library(saved) != nil else { return }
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
