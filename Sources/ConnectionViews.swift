import TailRoveCore
import SwiftUI

struct SavedComputerRow: View {
    let computer: Computer
    let active: Bool
    let favorite, recent: Bool
    let refresh: Int
    let select, connect: () -> Void
    @ViewState private var availability = ComputerAvailability.checking

    struct Check: Equatable {
        let computer: Computer
        let refresh: Int
    }

    var body: some View {
        Button(action: select) {
            HStack(spacing: 9) {
                Image(systemName: favorite ? "star.fill" : recent ? "clock" : "desktopcomputer")
                    .frame(width: 18).foregroundStyle(favorite ? Color.orange : Color.accentColor)
                    .help(favorite ? "Favorite" : recent ? "Recently connected" : "Saved computer")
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

struct Editor: View {
    @ViewState var name: String
    @ViewState var address: String
    @ViewState var local: String
    let editing: Bool
    let save: (String, String, String?) throws -> Void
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
                        try save(name.trimmingCharacters(in: .whitespacesAndNewlines), link, lan)
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.textFieldStyle(.roundedBorder).controlSize(.large).padding(24).frame(width: 410)
    }
}

extension Editor {
    // Use one snapshot for both validation and all fields in the edit form.
    init(profile: Computer?, draftName: String, draftAddress: String,
         save: @escaping (String, String, String?) throws -> Void) {
        self.init(name: profile?.name ?? draftName, address: profile?.address ?? draftAddress,
                  local: profile?.lanAddress ?? "", editing: profile != nil, save: save)
    }
}

struct DiscoveryView: View {
    let saved: [Computer]
    let refreshSaved: () -> Void
    let save: (FoundComputer) -> Void
    let connect: (FoundComputer, Bool) -> Void
    @StateObject private var discovery = Discovery()
    @ViewState private var search = ""

    @ViewState private var networkRevision = 0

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
                    Task {
                        await DiscoveryChecks.shared.invalidate()
                        await discovery.refresh(force: true)
                        refreshSaved()
                    }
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
                        heading("TailRemote hosts", count: hosts.count)
                        ForEach(hosts) { device in deviceRow(device) }
                    } else if !discovery.loading {
                        ContentUnavailableView(search.isEmpty ? "No computers found" : "No matching computers",
                            systemImage: "network", description: Text(search.isEmpty ?
                                "Start TailRemote on another computer or use Quick Connect." : "Try a different name."))
                    }
                }
            }
            Divider()
            Label("Choose connection preferences in Settings or for each saved computer.", systemImage: "checkmark.shield")
                .foregroundStyle(.secondary).font(.callout)
        }
        .padding(24).background(Color(nsColor: .controlBackgroundColor))
        .task(id: networkRevision) { await discovery.run() }
        .onReceive(NotificationCenter.default.publisher(for: DiscoveryChecks.pathChange)) { _ in
            networkRevision &+= 1
        }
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
                        Text([item.system, item.route, discovery.metadata(item) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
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

struct PairComputer: View {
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
            Text("Enter the passcode or paste the Direct Network link from TailRemote on the other Mac. Only pair on a trusted LAN. HTTP exposes the passcode and clipboard to anyone monitoring this connection.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Passcode or Direct Network link", text: $passcode).textFieldStyle(.roundedBorder)
                .controlSize(.large).focused($focused).onAppear { focused = true }
            Text(pair.networkID == nil ? "This network has no recognizable gateway. Use the passcode once." :
                    "This Mac encrypts the LAN passcode locally with its Secure Enclave. The pairing applies only to this network.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { session.disconnect() }.keyboardShortcut(.cancelAction)
                Spacer()
                if pair.tail != nil {
                    Button("HTTPS + direct media") { session.retryEncrypted() }
                        .help("Encrypt setup, clipboard and files. Video can use LAN.")
                    Button("Tailscale only") { session.retry(tailscaleOnly: true) }
                }
                Button(pair.networkID == nil ? "Connect" : "Pair & Connect") {
                    session.pair(pair, input: passcode)
                    passcode = ""
                }.keyboardShortcut(.defaultAction).disabled(passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.frame(maxWidth: 640).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
