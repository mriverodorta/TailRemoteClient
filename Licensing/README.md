# TailRove distribution notices

[Download the full supplemental notices](Third%20Party%20Notices.txt). These cover WebRTC M158 used by TailRove and all fourteen legacy TailRemote Client releases from 1.0.0-rc.1 through 1.7.2. The supplement leaves original signatures, checksums and license terms intact. For each release, select the matching v-prefixed tag in this repository to obtain the application source and build scripts. See the [application license](../LICENSE).

The project distributes a viewer. It does not ship the TailRemote host or a Tailscale VPN implementation. Those separately installed products have their own authors and terms. No affiliation or endorsement is implied.

## How to check the inventory

- [stasel/WebRTC 158.0.0](https://github.com/stasel/WebRTC/releases/tag/158.0.0) supplies the framework and symbols. See its [build recipe](https://github.com/stasel/WebRTC/blob/158.0.0/scripts/build.sh), the [WebRTC revision](https://webrtc.googlesource.com/src/+/fb1c41a93d92d4188f068f437d80ef2c4b50c3a9/), [DEPS](https://webrtc.googlesource.com/src/+/fb1c41a93d92d4188f068f437d80ef2c4b50c3a9/DEPS) and [upstream license mapping](https://webrtc.googlesource.com/src/+/fb1c41a93d92d4188f068f437d80ef2c4b50c3a9/tools_webrtc/libs/generate_licenses.py).
- [Components.tsv](Components.tsv) maps 26 distinct third_party directory names from the arm64 macOS, iOS and iOS Simulator DWARF compilation units and line tables to their primary notices. Counts of named compilation units were 2,189, 2,210 and 2,205 respectively. Directory names include header-only inputs and nested projects. The same name can cover multiple components. For example, the Rust toolchain includes compiler-builtins, stdarch, libc 0.2.189 and rustc-demangle 0.1.28. The supplier debug information identifies Rust revision 8a9dd7abdf013ec10cfeaaa3685feba18ef1c90c and LLVM revision e063be79adf127cce301fe5948273102a33012b6.
- [Manifest.tsv](Manifest.tsv) records the URL, exact byte range and SHA-256 for each unmodified text. The bundle includes upstream notices beyond the observed names to cover supporting inputs. It includes the AOM patent license, the WebRTC, libyuv and WebM patent texts, nested MIT attributions and the IJG acknowledgment. The upstream generator's legacy third-party base64 path was absent. Observed base64 units belong to WebRTC and BoringSSL.
- The inventory is evidence from shipped binaries. Optimizations, generated code and stripped paths can hide inputs. It cannot establish all patent rights, replace the vendor's full GN dependency graph, or attest to App Store eligibility.

Run from the repository root on macOS. The first command needs no network. The second check uses both original, unmodified zip files in a local directory and verifies their SHA-256 digests and corresponding Mach-O UUIDs.

```sh
python3 Licensing/verify.py
python3 Licensing/verify.py --vendor /path/to/downloads
```

The build checks the reviewed input hashes before copying resources. When changing the SDK, repeat the inventory for every shipped slice, reconcile upstream revisions and license terms, inspect additional attribution, patent, source and privacy requirements, then update the manifests, verifier and checksums together. Do not accept a replacement by changing the download hash alone.
