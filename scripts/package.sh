#!/bin/bash
# Private transport package, signed for the Macs using the same local identity.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
signer=$(scripts/local-signing.sh)
rule="identifier \"local.tailremoteclient.viewer\" and certificate leaf = H\"$signer\""
verify() {
    /usr/bin/codesign --verify --strict --deep -R="$rule" "$1"
    for binary in "$1/Contents/MacOS/TailRemoteClient" "$1/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"; do
        [[ "$(lipo -archs "$binary")" == arm64 ]]
    done
    /usr/bin/plutil -extract ViewerBuildTime raw "$1/Contents/Info.plist" >/dev/null
}
app=.build/TailRemoteClient.app
verify "$app"
work=$(mktemp -d /private/tmp/TailRemoteClient-package.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
ditto -c -k --keepParent "$app" "$work/TailRemoteClient.zip"
ditto -x -k "$work/TailRemoteClient.zip" "$work/unpacked"
verify "$work/unpacked/TailRemoteClient.app"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}" Sources/{Protocol,ViewerUpdate}.swift Tests/UpdateTests.swift -o "$work/verify"
"$work/verify" "$work/unpacked/TailRemoteClient.app" "$rule" "$@"
mv "$work/TailRemoteClient.zip" .build/
cd .build
shasum -a 256 TailRemoteClient.zip > TailRemoteClient.zip.sha256
shasum -a 256 -c TailRemoteClient.zip.sha256
