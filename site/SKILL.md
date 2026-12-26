---
name: install-tailrove
description: Install and verify the stable TailRove viewer on an Apple silicon Mac. Use for client installation requests, not for hosting a desktop or installing TailRemote Server.
---

# Install TailRove for Mac

Install the viewer only on the Mac the user selected. Do not change the remote Mac, install a server, enroll in a network or enable remote control.

## Check this Mac

- Require macOS 14 or later (`sw_vers -productVersion`) and Apple silicon (`sysctl -n hw.optional.arm64` returns `1`). Stop on an unsupported Mac.
- Check /Applications and ~/Applications for TailRove.app and TailRemote Client.app. Check the installed version and signing identity before choosing an update path. Leave active sessions alone. Never run the two copies together.
- An existing public TailRove 1.8.0 or later may still have the old filename. If it is already current, report that and stop. Otherwise use **TailRove → Check for Updates…**.
- For TailRemote Client 1.7.2 or earlier, follow the [manual migration](https://tailrove.com/#migration). Quit the old viewer including its menu bar item when idle. Install the verified TailRove.app in the same Applications directory. Preserve the older copy, saved computers, pairing files and settings. Verify the new copy before the user retires the old one.
- Keep development builds and user settings intact. If a development build occupies /Applications, use ~/Applications for the public build. Never overwrite a conflicting app.

## Get the stable release

Use [the latest GitHub release](https://github.com/mriverodorta/TailRove/releases/latest) or its [public release metadata](https://api.github.com/repos/mriverodorta/TailRove/releases/latest). Require the repository mriverodorta/TailRove, a published stable tag of the form `vX.Y.Z` with numeric components, and these two exact assets from that tag:

- `TailRove-X.Y.Z-arm64.dmg`
- `TailRove-X.Y.Z-arm64.dmg.sha256`

In v1.8.0, select only the two TailRove assets. Ignore the legacy TailRemoteClient transition image, which exists for older updaters. For the 1.8.0 TailRove DMG only, also require 10,181,173 bytes and SHA-256 `837746025d97deb5392f1ec280d6a341bee9519c00e59b0527e9bee6d04b1f97`. Check size and digest against release metadata for all versions.

Use a fresh private temporary directory. Download both over HTTPS, following only HTTPS redirects. Keep macOS quarantine metadata intact. Do not use a third-party mirror or run downloaded scripts.

## Verify before installing

Stop on any unexpected name, version, signature, digest or verification failure. Never execute the checksum file or use it as shell input.

1. Require a single SHA-256 digest and the exact DMG basename in the checksum file. Compare it with `shasum -a 256` of the downloaded DMG. Check the release asset digest too when available.
2. Run `codesign --verify --strict` on the DMG. Check that `codesign -d --verbose=4` reports identifier `com.mriverodorta.TailRemoteClient.release`.
3. Check the signing certificate for **both** the DMG and the app. In a fresh temporary directory per check, use `codesign -d --extract-certificates "$artifact"` with the absolute artifact path. Run `shasum -a 256 codesign0` on the extracted leaf certificate. Require this release certificate fingerprint from the [client README](https://github.com/mriverodorta/TailRove#install-the-stable-release), ignoring case and colons:

   `0E:B8:98:80:4B:FB:A9:86:2D:94:59:4B:2F:69:EC:35:DB:BC:D6:92:92:AB:6A:49:C2:4C:93:7E:71:B2:9C:F1`

4. Create an empty temporary mount point. Use `diskutil image attach --readOnly --nobrowse --mountPoint "$mount" "$dmg"` or, on older systems, `hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$dmg"`. Inspect **TailRove.app** there. Verify its certificate as above and run `codesign --verify --deep --strict` on the bundle. In Contents/Info.plist require CFBundleIdentifier `com.mriverodorta.TailRemoteClient` and CFBundleShortVersionString equal to the selected version without the leading v.

## Install and finish

1. Copy the verified app with Finder or `ditto` to an unused destination in /Applications or ~/Applications. Do not use sudo. Verify the installed bundle again, including its signature, signer and version.
2. On success or failure, eject only the volume you mounted with `diskutil eject "$mount"`. Confirm detachment before removing your temporary directory. Keep any pre-existing apps and data.
3. Explain that the release is self-signed and Apple has not notarized it. Open the installed copy. If macOS blocks an unidentified developer, let the user decide whether to follow [Apple’s Open Anyway instructions](https://support.apple.com/en-us/102445). Never disable Gatekeeper, remove quarantine or change trust settings. Stop on damage or malware warnings.
4. Report the installed path, version, verification result and any pending approval. Confirm launch only if observed. Point to [connection instructions](https://tailrove.com/#remote-setup). Leave permissions, pairing and transfer settings to the user unless separately requested. Installation does not authorize taking over a session, reversing control or creating a virtual display. Never ask for passwords, passcodes or pairing links in chat.
