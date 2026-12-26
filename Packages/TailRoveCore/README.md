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
- Keep WebRTC, rendering, device permissions, gestures, clipboard consent and file selection in the platform app. The Mac companion stays in the Mac target.

## Shared Apple media

Compile the files in [scripts/apple-media-files.txt](../../scripts/apple-media-files.txt) together in the app target, using the same revision as this package. They share the Mac receiver, VideoToolbox decoder, HDR surfaces, frame pacing, statistics, picture recovery and control messages. Link the matching WebRTC framework for the target platform. The version and archive checksum are in [scripts/build.sh](../../scripts/build.sh). The package itself remains independent of WebRTC.

- Implement `@MainActor ReceiverClipboard` for the platform clipboard or omit it. Authorize the copy operation before accepting any clipboard bytes in `receive(_:)`. Clear pending requests in `receiverDidClose()`. A linked receiver can share the primary adapter and does not cancel its work.
- Construct `StreamPolicy(display:hevc:allowHDR:automatic:headroom:)` with the target display, hardware availability and local playback preferences. Pass the resulting HEVC and HDR flags to `Receiver(clipboard:hevc:hdr:restrictMedia:linked:)`. Use `restrictMedia: true` for Tailscale-only mode.
- Wrap `try await receiver.offer()` with the policy's `offer(_:display:client:limit:)`. Apply the answer with `try await receiver.accept(_:)`. Attach the platform renderer to `receiver.track`. Remove the renderer and call `receiver.close()` on teardown.

## File transfers

Keep file permissions and session authorization valid through the transfer. On iOS, use a user-selected directory or an app-owned file URL. Keep security-scoped resources open for the entire operation. Stage files from providers that cannot supply regular local files.

1. Call `SendItem.collect(_:)` off the main actor. Show the batch and destination for confirmation. Use `TransferCheckpoint` to recheck the session before sending each item.
2. Use `SignalingClient.upload(_:to:progress:beforeSending:)` with `TransferProgress(limit: item.size) { bytes in ... }`. The callback may run off the main actor. The client snapshots regular files privately before invoking the final authorization check. Use `.clipboard` for application drops. Keep returned paths for `dropFiles(_:at:)`.
3. Accept remote file offers through `RemoteFile.decode(_:)` only after explicit copy intent. Confirm the destination and call `TransferSpace.check(folder:total:largest:)` before a batch. Call `download(_:into:progress:)` with a limit equal to each file's size. The destination must support a private staging directory and an exclusive rename. Existing files stay intact. macOS adds its quarantine marker on the destination volume before delivery.

## Testing

Run `swift test` in this folder with XCTest available. On a Mac with only Command Line Tools, the parent project's `scripts/build.sh --test-only` runs the same public contract as a standalone executable and exercises the Mac integration.

The package follows the repository's [AGPL-3.0-only license](../../LICENSE). The [notices](../../Licensing/Third%20Party%20Notices.txt) describe the additional components distributed in the Mac app.
