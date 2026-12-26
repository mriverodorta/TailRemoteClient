#!/bin/bash
# Verify the exact 1.7.2 release updater and TailRove against disposable installed copies.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d /private/tmp/TailRove-transition.XXXXXXXX)
mounted=false
cleanup() {
    if $mounted; then hdiutil detach -quiet "$work/volume" || return 1; fi
    rm -rf "$work"
}
trap cleanup EXIT
version=1.8.0
source_commit=e80e2087b0a5297464308683c3ce3a79f0d97071
[[ $(git rev-parse 'v1.7.2^{commit}') == "$source_commit" ]]
mkdir "$work/prior"
git archive "$source_commit" Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage,LocalNetwork,LANPasscodes}.swift \
    Tests/{ReleaseImageTests,PasscodeTests,HostedUpdate}.swift | tar -xf - -C "$work/prior"
signer=$(scripts/release-signing.sh)
id=com.mriverodorta.TailRemoteClient
rule="identifier \"$id\" and certificate leaf = H\"$signer\""
name=TailRemoteClient-1.7.2-arm64.dmg
curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 --max-time 120 --max-filesize 67108864 \
    "https://github.com/mriverodorta/TailRemoteClient/releases/download/v1.7.2/$name" -o "$work/$name"
echo "33e40301efe9a8fa6f805dbae107555e0f0bc1690174fb0761355a4bb5e3a796  $work/$name" | shasum -a 256 -c -
codesign --verify --strict -R="identifier \"$id.release\" and certificate leaf = H\"$signer\"" "$work/$name"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/volume" "$work/$name"
mounted=true
for folder in legacy current; do
    mkdir "$work/$folder"
    ditto "$work/volume/TailRemote Client.app" "$work/$folder/TailRemote Client.app"
done
hdiutil detach -quiet "$work/volume"
mounted=false
common=(-swift-version 6 -warnings-as-errors -D PUBLIC_RELEASE -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}")
old=("$work/prior/Sources/"{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift)
if [[ ${1:-} == --hosted ]]; then
    # Only while the old GitHub repository still has this version as latest.
    swiftc "${common[@]}" "${old[@]}" "$work/prior/Tests/HostedUpdate.swift" -o "$work/hosted"
    "$work/hosted" "$work/legacy/TailRemote Client.app" 1.7.2 "$version" "$rule"
    exit
fi
source scripts/core.sh
compile_core -Osize
swiftc "${common[@]}" "$work/prior/Sources/"{Protocol,ViewerUpdate,LocalNetwork,LANPasscodes}.swift \
    "$work/prior/Tests/PasscodeTests.swift" -o "$work/save"
swiftc "${common[@]}" "${core_module[@]}" Sources/{Protocol,ViewerUpdate,LocalNetwork,LANPasscodes}.swift \
    Tests/PasscodeTests.swift -o "$work/read"
"$work/save" save "$work/pairings"
"$work/read" verify "$work/pairings"
if [[ ${1:-} == --pairing-only ]]; then exit; fi
swiftc "${common[@]}" "${old[@]}" "$work/prior/Tests/ReleaseImageTests.swift" -o "$work/bridge"
swiftc "${common[@]}" "${core_module[@]}" Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift \
    Tests/ReleaseImageTests.swift -o "$work/canonical"
out=".build/releases/$version"
"$work/bridge" "$work/legacy/TailRemote Client.app" "$out/TailRemoteClient-$version-arm64.dmg" "$version" "$rule"
"$work/canonical" "$work/current/TailRemote Client.app" "$out/TailRove-$version-arm64.dmg" "$version" "$rule"
for folder in legacy current; do
    contents="$work/$folder/TailRemote Client.app/Contents"
    [[ $(plutil -extract CFBundleDisplayName raw "$contents/Info.plist") == TailRove ]]
    [[ $(plutil -extract ViewerReleaseVersion raw "$contents/Info.plist") == "$version" ]]
    cmp LICENSE "$contents/Resources/LICENSE.txt"
    cmp "Licensing/Third Party Notices.txt" "$contents/Resources/Third Party Notices.txt"
    cmp "$out/TailRove.app/Contents/Resources/WebRTC-LICENSE.txt" "$contents/Resources/WebRTC-LICENSE.txt"
    codesign --verify --strict --deep -R="$rule" "$work/$folder/TailRemote Client.app"
done
echo "Both 1.7.2 migrations verified with the release identity and complete notices."
