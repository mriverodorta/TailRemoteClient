#!/bin/bash
# Create a private candidate locally. This script never tags or publishes.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
bridge=false
if [[ "${1:-}" == --bridge ]]; then
    [[ $# == 3 && $2 == --release && $3 == 1.8.0 ]] || exit 2
    bridge=true
    shift
fi
product=TailRove
bundle=TailRove
if $bridge; then product=TailRemoteClient; bundle="TailRemote Client"; fi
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
app="$out/TailRove.app"
[[ "${version%-rc.*}" == "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" ]]
if [[ $# != 0 ]]; then
    [[ "$version" == "$(plutil -extract ViewerReleaseVersion raw "$app/Contents/Info.plist")" ]]
    [[ ! -e "$out/$product-$version-arm64.dmg" ]] || exit 1
fi
codesign --verify --deep --strict -R="identifier \"$identifier\" and certificate leaf = H\"$signer\"" "$app"
test -s "$app/Contents/Resources/WebRTC-LICENSE.txt"
cmp LICENSE "$app/Contents/Resources/LICENSE.txt"
work=$(mktemp -d /private/tmp/TailRove-image.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/volume"
staged="$work/volume/$bundle.app"
ditto "$app" "$staged"
if $bridge; then
    # 1.7.2 pins both the volume entry and the executable name.
    mv "$staged/Contents/MacOS/TailRove" "$staged/Contents/MacOS/TailRemoteClient"
    plutil -replace CFBundleExecutable -string TailRemoteClient "$staged/Contents/Info.plist"
    codesign --force --sign "$signer" --timestamp=none "$staged"
    codesign --verify --strict --deep -R="identifier \"$identifier\" and certificate leaf = H\"$signer\"" "$staged"
fi
ln -s /Applications "$work/volume/Applications"
cp LICENSE "$work/volume/LICENSE.txt"
if [[ $# != 0 ]]; then
    printf 'TailRove %s, AGPL-3.0-only. Provided without warranty.\nSource and build scripts: https://github.com/mriverodorta/TailRove/tree/v%s\n' "$version" "$version" > "$work/volume/Source.txt"
fi
notices="$work/volume/Third Party Notices.txt"
scripts/install-notices.sh --check
cmp "Licensing/Third Party Notices.txt" "$staged/Contents/Resources/Third Party Notices.txt"
cp "$staged/Contents/Resources/Third Party Notices.txt" "$notices"
name="$product-$version-arm64.dmg"
hdiutil create -quiet -srcfolder "$work/volume" -format UDZO -fs HFS+ -volname "TailRove" "$work/$name"
codesign --sign "$signer" --timestamp=none --identifier "$identifier.release" "$work/$name"
codesign --verify --strict -R="identifier \"$identifier.release\" and certificate leaf = H\"$signer\"" "$work/$name"
# Test against a disposable, older fixture. Only the fixture gets a synthetic version.
ditto "$app" "$work/Previous.app"
if [[ $# != 0 ]]; then plutil -remove ViewerReleaseVersion "$work/Previous.app/Contents/Info.plist"; fi
plutil -replace CFBundleShortVersionString -string 0.0.0 "$work/Previous.app/Contents/Info.plist"
plutil -replace ViewerBuildTime -integer 1 "$work/Previous.app/Contents/Info.plist"
codesign --force --sign "$signer" --timestamp=none "$work/Previous.app"
source scripts/core.sh
compile_core -Osize
swiftc "${core_module[@]}" ${flags[@]+"${flags[@]}"} -swift-version 6 -warnings-as-errors -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}" \
    Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift Tests/ReleaseImageTests.swift -o "$work/test"
"$work/test" "$work/Previous.app" "$work/$name" "$version" "identifier \"$identifier\" and certificate leaf = H\"$signer\""
mv "$work/$name" "$out/"
cd "$out"
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
