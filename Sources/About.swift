import SwiftUI

struct LicenseLinks: View {
    var body: some View {
        ForEach(["LICENSE", "Third Party Notices", "WebRTC-LICENSE"], id: \.self) { name in
            if let file = Bundle.main.url(forResource: name, withExtension: "txt") {
                Button(name == "LICENSE" ? "License (AGPLv3)" : name == "WebRTC-LICENSE" ? "WebRTC License" : name) {
                    NSWorkspace.shared.open(file)
                }
            }
        }
    }
}

struct AboutTailRove: View {
    @MainActor private static var panel: NSPanel?

    @MainActor static func show() {
        if panel == nil {
            let window = NSPanel(contentViewController: NSHostingController(rootView: AboutTailRove()))
            window.title = "About TailRove"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
        }
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
    }

    var body: some View {
        VStack(spacing: 12) {
            TailRoveMark().frame(width: 86, height: 86)
            Text("TailRove").font(.largeTitle.bold())
            Text("Version " + SessionReport.clientBuild).foregroundStyle(.secondary)
            Text("Independent remote desktop viewer for TailRemote Server.")
                .multilineTextAlignment(.center)
            Divider()
            Link("Source Code", destination: GitHubRelease.source)
            LicenseLinks()
        }
        .buttonStyle(.link)
        .padding(24)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}
