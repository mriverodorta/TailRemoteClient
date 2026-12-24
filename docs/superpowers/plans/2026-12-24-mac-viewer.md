# Native Mac viewer implementation plan

**Goal** Build a standalone viewer for TailRemote 2.4.0 on Apple Silicon.
**Architecture** SwiftUI owns presentation. A session owns HTTPS signaling, libwebrtc and the lifetime of its data channel. AppKit translates local events and displays native video.
**Tech stack** Swift, macOS 14+, Metal, WebRTC M158, Swift command line tools.

## Global constraints

No browser engine. Keep real device details outside source control. Use normal TLS validation. Avoid injecting input during live verification.

### 1. Transport

- [x] Pin the checksum in scripts/build.sh and extract only the Mac framework.
- [x] Check address validation in Tests/Checks.swift. Reject token URLs and unrelated domains.
- [x] Implement Sources/Protocol.swift and Sources/Session.swift. Exchange a receive-only offer and delete the returned session on disconnect.
- [x] Check decoded frames and open input with the synthetic loopback test and a live Mac session.

### 2. Input and display

- [x] Check center, edges, margins and reference binary packets in Tests/Checks.swift.
- [x] Implement Sources/Desktop.swift with aspect fit rendering and focused AppKit input. Release held input on focus loss.

### 3. Application

- [x] Implement Sources/App.swift with saved hosts, editing, full screen, cancellation and retry.
- [x] Run scripts/build.sh, verify the signed bundle and launch it. Document usage, tested scope and limits in README.md.
