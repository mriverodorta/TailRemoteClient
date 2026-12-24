# Native Mac viewer

The viewer opens a saved computer or a pasted Tailscale HTTPS address in one Mac window. SwiftUI manages the library, connection progress, retry, full screen and disconnect. Store names and addresses locally. Accept only HTTPS ts.net hosts without credentials or token URLs. Respect system trust and never follow redirects to other hosts.

Use native WebRTC M158, the version used by the TailRemote 2.4.0 receiver benchmarks. Fetch display metadata, negotiate a receive-only H.264 stream and open the input channel. Present frames with Metal. Translate focused AppKit events into the host’s binary input protocol. Release keys and buttons on focus loss. Close only the current viewer session. Never start a session on launch.

Verify framing, address handling and geometry in isolation. Exercise a real connection without sending keystrokes or moving the pointer. Leave the host and other viewers intact. First version excludes audio, clipboard, file transfer, direct LAN tokens and remote display changes.
