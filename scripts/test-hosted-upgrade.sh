#!/bin/bash
# Run after publication. The shipping updater fetches the second release.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 2 ]] || { echo "Usage: $0 1.0.0-rc.1 1.0.0-rc.2" >&2; exit 2; }
for version in "$@"; do
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]] || exit 2
done
signer=$(scripts/release-signing.sh)
identifier=com.mriverodorta.TailRemoteClient
work=$(mktemp -d /private/tmp/TailRove-hosted.XXXXXXXX)
mounted=false
cleanup() {
    if $mounted; then hdiutil detach -quiet "$work/volume" || return 1; fi
    rm -rf "$work"
}
trap cleanup EXIT
product=TailRove
bundle=TailRove
if [[ "$1" =~ ^1\.[0-7]\. ]]; then product=TailRemoteClient; bundle="TailRemote Client"; fi
name="$product-$1-arm64.dmg"
curl --proto '=https' --proto-redir '=https' -fsSL --max-filesize 67108864 --max-time 120 --retry 2 \
    "https://github.com/mriverodorta/TailRove/releases/download/v$1/$name" -o "$work/$name"
codesign --verify --strict -R="identifier \"$identifier.release\" and certificate leaf = H\"$signer\"" "$work/$name"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/volume" "$work/$name"
mounted=true
ditto "$work/volume/$bundle.app" "$work/TailRove.app"
hdiutil detach -quiet "$work/volume"
mounted=false
source scripts/core.sh
compile_core -Osize
swiftc "${core_module[@]}" -D PUBLIC_RELEASE -swift-version 6 -warnings-as-errors -target arm64-apple-macosx14.0 \
    -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}" Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift \
    Tests/HostedUpdate.swift -o "$work/verify"
"$work/verify" "$work/TailRove.app" "$1" "$2" "identifier \"$identifier\" and certificate leaf = H\"$signer\""
