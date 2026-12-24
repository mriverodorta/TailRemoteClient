#!/bin/bash
# Create a private candidate locally. This script never tags or publishes.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
out=.build
flags=()
if [[ $# == 0 ]]; then
    signer=$(scripts/local-signing.sh)
    identifier=local.tailremoteclient.viewer
    version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
else
    [[ $# == 2 && "$1" == --release ]] || exit 2
    signer=$(scripts/release-signing.sh)
    identifier=com.mriverodorta.TailRemoteClient
    version=$2
    flags=(-D PUBLIC_RELEASE)
    out=".build/releases/$version"
fi
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$ ]] || exit 2
app="$out/TailRemoteClient.app"
[[ "${version%-rc.*}" == "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" ]]
if [[ $# != 0 ]]; then
    [[ "$version" == "$(plutil -extract ViewerReleaseVersion raw "$app/Contents/Info.plist")" ]]
    [[ ! -e "$out/TailRemoteClient-$version-arm64.dmg" ]] || exit 1
fi
codesign --verify --deep --strict -R="identifier \"$identifier\" and certificate leaf = H\"$signer\"" "$app"
test -s "$app/Contents/Resources/WebRTC-LICENSE.txt"
cmp LICENSE "$app/Contents/Resources/LICENSE.txt"
work=$(mktemp -d /private/tmp/TailRemoteClient-image.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/volume"
ditto "$app" "$work/volume/TailRemote Client.app"
ln -s /Applications "$work/volume/Applications"
cp LICENSE "$work/volume/LICENSE.txt"
if [[ $# != 0 ]]; then
    printf 'TailRemote Client %s, AGPL-3.0-only. Provided without warranty.\nSource and build scripts: https://github.com/mriverodorta/TailRemoteClient/tree/v%s\n' "$version" "$version" > "$work/volume/Source.txt"
fi
notices="$work/volume/Third Party Notices.txt"
curl -fLsS --retry 2 https://raw.githubusercontent.com/stasel/WebRTC/158.0.0/LICENSE.md -o "$notices"
[[ "$(shasum -a 256 "$notices" | cut -d' ' -f1)" == 843529896bae499c92af3ecade86855128f930334ba97530695ccecef56e966d ]]
name="TailRemoteClient-$version-arm64.dmg"
hdiutil create -quiet -srcfolder "$work/volume" -format UDZO -fs HFS+ -volname "TailRemote Client" "$work/$name"
codesign --sign "$signer" --timestamp=none --identifier "$identifier.release" "$work/$name"
codesign --verify --strict -R="identifier \"$identifier.release\" and certificate leaf = H\"$signer\"" "$work/$name"
# Test against a disposable, older fixture. Only the fixture gets a synthetic version.
ditto "$app" "$work/Previous.app"
if [[ $# != 0 ]]; then plutil -remove ViewerReleaseVersion "$work/Previous.app/Contents/Info.plist"; fi
plutil -replace CFBundleShortVersionString -string 0.0.0 "$work/Previous.app/Contents/Info.plist"
plutil -replace ViewerBuildTime -integer 1 "$work/Previous.app/Contents/Info.plist"
codesign --force --sign "$signer" --timestamp=none "$work/Previous.app"
swiftc ${flags[@]+"${flags[@]}"} -swift-version 6 -warnings-as-errors -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}" \
    Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift Tests/ReleaseImageTests.swift -o "$work/test"
"$work/test" "$work/Previous.app" "$work/$name" "$version" "identifier \"$identifier\" and certificate leaf = H\"$signer\""
mv "$work/$name" "$out/"
cd "$out"
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
