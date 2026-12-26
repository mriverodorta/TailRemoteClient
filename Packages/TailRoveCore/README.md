# TailRoveCore

Shared Swift 6 library for macOS 14 and iOS/iPadOS 17 or later. The package uses Apple frameworks only. It has no binary dependency, app entitlement, stored credentials or UI. The Mac build statically links these sources through `scripts/core.sh`.

## Integration

Add this directory as a local Swift package and link the **TailRoveCore** library. For reproducible builds, check out the corresponding TailRove tag or commit. Build the shared module once per target. Do not copy its source into another app target.

```swift
import TailRoveCore

func openDesktop(_ address: String) async throws -> (SignalingClient, String) {
    let client = SignalingClient(endpoint: try Endpoint(address))
    let host: RemoteHost = try await client.status()
    return (client, try host.selectedDisplay())
}
```

- Use `RemoteHost` to avoid ambiguity with Foundation.Host. Treat malformed ownership as unknown. Check permissions, active sessions and user approval before an offer.
- Use `LANAddress` only for a directly attached private network. Supply a network identity check to `SignalingClient(lan:validateNetwork:)`. The caller owns consent, credential storage and network identity. Direct HTTP is unencrypted.
- Exchange SDP through `Offer`, `Answer` and `SignalingClient`. Keep session IDs from validated answers and close the exact session on disconnect. Restrict SDP with `MediaPath.tailOnly` on both sides for a Tailscale-only connection.
- Pass top-left display coordinates through `Geometry` and `Wire` for input. Use `FramePacing`, `HEVCAccessUnit`, `StreamHealth` and `FrameIntervals` with a platform video renderer.
- Keep WebRTC, rendering, device permissions, gestures, clipboard consent and file access in the platform app. The Mac companion stays in the Mac target.

Run `swift test` in this folder with XCTest available. On a Mac with only Command Line Tools, the parent project's `scripts/build.sh --test-only` runs the same public contract as a standalone executable and exercises the Mac integration.

The package follows the repository's [AGPL-3.0-only license](../../LICENSE). The [notices](../../Licensing/Third%20Party%20Notices.txt) describe the additional components distributed in the Mac app.
