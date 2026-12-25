# TailRemote Client changelog

## Unreleased

- Keep a second desktop open when switching to **Single** or closing the extra window. Its video stops until you return. Disconnecting removes the temporary display.
- Remember **Combined** or **Separate Windows** per computer. Reconnect to reopen the layout, including a virtual second screen, when the remote displays are compatible.
- Restore still-open windows to their previous positions on a recreated virtual display. This requires an approved remote client with Window Management enabled. Adjust all three preferences in **Displays → Workspace for this Mac**.

- Drag windows between remote desktops in **Combined** and **Separate Windows**. Enable Window Management on the remote Mac and approve the viewer in Audio. Server-only connections retain single-screen dragging.
- Extend a Mac with one physical display. Choose **Separate Windows** to put its main desktop and a virtual desktop on different local monitors, or **Combined** to view both together. No server changes are required.
- Match the new virtual display to a second local monitor, including Retina scaling. A full-screen viewer can open the second window full screen automatically. Existing virtual displays keep their settings.
- Fix additional windows opening on the main monitor. Wait for temporary display cleanup before closing the main connection or quitting.

## [1.2.0](https://github.com/mriverodorta/TailRemoteClient/releases/tag/v1.2.0) · Simultaneous displays

- View multiple remote screens simultaneously in **Combined** or **Separate Windows**. Switch layouts without reconnecting. Extended Sidecar displays work when the host reports them separately.
- Control each display with its own pointer coordinates. Use the numbered shortcuts to focus windows or return to one screen from Combined.
- Target 60 FPS per screen with **Optimize multiple displays for motion**. The client can request smaller video streams for large desktops. Single view restores full resolution. Turn off the option in the display menu to retain native detail.
- Keep the first display playing while additional displays negotiate their WebRTC connections. Balanced and Smooth spread late frame batches over the available playback time independently on each screen.
- Keep standard remote audio on one stream. Multiple displays suspend virtual matching and release Grab Audio. Choose **Automatic** to resume display matching.

Open the arrow beside the numbered monitors to choose a layout. No server changes are required.

[Compare with 1.1.0](https://github.com/mriverodorta/TailRemoteClient/compare/v1.1.0...v1.2.0)

## [1.1.0](https://github.com/mriverodorta/TailRemoteClient/releases/tag/v1.1.0) · Multiple displays

- **Switch screens from either toolbar.** Click a numbered monitor in a window or in full screen. The resolution moves to the selected screen with a short animation. The viewer respects Reduce Motion.
- **Find the right screen.** Open the arrow beside the monitors to see names, the main display and a clickable diagram. An iPad extending the remote Mac through Sidecar can appear here too.
- **Use the keyboard.** Control-Command-1 through 9 select a display, even during keyboard capture. Control-Command-0 resumes automatic display matching. The viewer pauses remote input until a new frame arrives.
- **Choose where to start.** Use **Start on** to save a preferred physical display per computer. If that screen is missing, the viewer opens the main display and keeps your preference. Switching screens during a session leaves that preference alone.
- **Match your desk.** Drag screens in **Arrange** to save a local diagram without changing the remote Mac’s settings. For automatic positions, run 1.1.0 on both Macs. On the remote Mac, approve the viewer for Grab Audio under **Settings → Audio**, then enable **Settings → Display → Share screen positions with the approved viewer**. Sharing is off by default and does not start audio.

The viewer shows one remote screen at a time. Switching works with TailRemote Server alone. No server changes are required.

[Compare with 1.0.0](https://github.com/mriverodorta/TailRemoteClient/compare/v1.0.0...v1.1.0)

## [1.0.0](https://github.com/mriverodorta/TailRemoteClient/releases/tag/v1.0.0) · First stable release

- Discover and save Macs over Tailscale and trusted local networks.
- Control a native remote desktop in a window or full screen, with keyboard capture and text clipboard sync.
- Use automatic virtual display matching, audio playback, stream diagnostics and signed updates.
- Optionally install the client on the remote Mac for window management and Grab Audio.
