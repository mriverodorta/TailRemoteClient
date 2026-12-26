#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_only=false
release=""
identifier=local.tailremoteclient.viewer
flags=()
if [[ "${1:-}" == "--test-only" ]]; then
    test_only=true
    shift
elif [[ "${1:-}" == "--release" ]]; then
    release=${2:?Specify a release version}
    [[ "$release" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$ ]] || exit 2
    identifier=com.mriverodorta.TailRemoteClient
    flags=(-D PUBLIC_RELEASE)
    signer=$(scripts/release-signing.sh)
    shift 2
else
    signer=$(scripts/local-signing.sh)
fi
keychain="$HOME/Library/Keychains/login.keychain-db"
work=$(mktemp -d /private/tmp/TailRove-build.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
source scripts/core.sh
scripts/install-notices.sh --check
archive="$work/WebRTC.zip"
if [[ -n "${WEBRTC_ARCHIVE:-}" ]]; then
    archive="$WEBRTC_ARCHIVE"
else
    curl -fLsS --retry 2 -o "$archive" https://github.com/stasel/WebRTC/releases/download/158.0.0/WebRTC-M158.xcframework.zip
fi
expected=dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912
actual=$(shasum -a 256 "$archive" | cut -d' ' -f1)
[[ "$actual" == "$expected" ]] || { echo "WebRTC checksum mismatch" >&2; exit 1; }
unzip -q "$archive" 'WebRTC.xcframework/macos-*/WebRTC.framework/*' -d "$work"
fw="$work/WebRTC.xcframework/macos-x86_64_arm64"
common=(-swift-version 5 -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}")
rtc=(-F "$fw" -framework WebRTC -Xlinker -rpath -Xlinker "$fw")
compile_core -enable-testing -D VIEWER_TESTS
swiftc "${common[@]}" "${core_module[@]}" Sources/Protocol.swift Tests/Checks.swift -o "$work/checks"
"$work/checks"
swiftc "${common[@]}" "${core_module[@]}" Sources/{Protocol,LocalNetwork,LANPasscodes}.swift Tests/PasscodeTests.swift -o "$work/passcodes"
"$work/passcodes" save "$work/pairings"
"$work/passcodes" verify "$work/pairings"
swiftc "${common[@]}" "${core_module[@]}" "${rtc[@]}" -whole-module-optimization -D VIEWER_TESTS ${flags[@]+"${flags[@]}"} Sources/*.swift Tests/{DiscoveryTests,DisplayTests,Improvements,TransferHTTP,Loopback}.swift -o "$work/loop"
"$work/loop" "$@" 2>"$work/rtc.log" || { grep 'Test failed' "$work/rtc.log" || true; exit 1; }
compile_core -Osize
swiftc "${common[@]}" "${core_module[@]}" -swift-version 6 -warnings-as-errors -parse-as-library -D CORE_STANDALONE \
    Packages/TailRoveCore/Tests/TailRoveCoreTests/CoreTests.swift -o "$work/core-tests"
"$work/core-tests"
if $test_only; then
    media=()
    while IFS= read -r file; do
        media+=("$file")
    done < scripts/apple-media-files.txt
    swiftc "${common[@]}" "${core_module[@]}" "${rtc[@]}" -swift-version 6 -warnings-as-errors \
        -parse-as-library -whole-module-optimization "${media[@]}" Tests/AppleMediaTests.swift -o "$work/apple-media"
    "$work/apple-media" 2>"$work/apple-media.log" || { cat "$work/apple-media.log" >&2; exit 1; }
    swiftc "${common[@]}" -swift-version 6 -warnings-as-errors -F "$fw" -whole-module-optimization -I "$work" -emit-sil Sources/*.swift -o /dev/null
    swiftc "${common[@]}" -D PUBLIC_RELEASE -swift-version 6 -warnings-as-errors -F "$fw" -whole-module-optimization -I "$work" -emit-sil Sources/*.swift -o /dev/null
    swiftc "${common[@]}" -D PUBLIC_RELEASE -swift-version 6 -warnings-as-errors \
        "${core_module[@]}" Sources/{Protocol,ViewerUpdate,GitHubRelease,ReleaseImage}.swift Tests/HostedUpdate.swift -o "$work/hosted"
    exit 0
fi
app="$work/TailRove.app"
mkdir -p "$app/Contents/"{Frameworks,MacOS,Resources} "$work/AppIcon.iconset"
cp Info.plist "$app/Contents/"
unzip -p "$archive" WebRTC.xcframework/LICENSE > "$app/Contents/Resources/WebRTC-LICENSE.txt"
build=$(date +%s)
plist="$app/Contents/Info.plist"
plutil -insert ViewerBuildTime -integer "$build" "$plist"
scripts/install-notices.sh "$app/Contents/Resources"
if [[ -n "$release" ]]; then
    plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
    plutil -replace CFBundleShortVersionString -string "${release%-rc.*}" "$plist"
    plutil -replace CFBundleVersion -string "$build" "$plist"
    plutil -insert ViewerReleaseVersion -string "$release" "$plist"
fi
swiftc "${common[@]}" Sources/Artwork.swift scripts/Icon.swift -o "$work/icon"
"$work/icon" "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
swiftc "${common[@]}" ${flags[@]+"${flags[@]}"} -swift-version 6 -warnings-as-errors -Osize -whole-module-optimization -Xlinker -dead_strip -F "$fw" -framework WebRTC \
    "${core_module[@]}" -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' Sources/*.swift -o "$app/Contents/MacOS/TailRove"
embedded="$app/Contents/Frameworks/WebRTC.framework"
ditto "$fw/WebRTC.framework" "$embedded"
# ditto can preserve both slices when copying a versioned framework.
rtc_binary="$embedded/Versions/A/WebRTC"
lipo "$rtc_binary" -thin arm64 -output "$work/WebRTC-arm64"
mv "$work/WebRTC-arm64" "$rtc_binary"
strip -x "$app/Contents/MacOS/TailRove"
for binary in "$rtc_binary" "$app/Contents/MacOS/TailRove"; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || { echo "Expected arm64 only" >&2; exit 1; }
done
rm -rf "$embedded/Versions/A/Headers" "$embedded/Versions/A/Modules" "$embedded/Headers" "$embedded/Modules"
# Sign from the inside out. Never replace the viewer with an ad hoc build.
for item in "$embedded" "$app"; do
    /usr/bin/codesign --force --timestamp=none --keychain "$keychain" --sign "$signer" "$item"
done
requirement="identifier \"$identifier\" and certificate leaf = H\"$signer\""
/usr/bin/codesign --verify --strict --deep -R="$requirement" "$app"
if ! /usr/bin/codesign -d -r- "$app" 2>&1 | grep -Fxiq "designated => $requirement"; then
    echo "Unexpected signing requirement. Keeping the installed viewer." >&2
    exit 1
fi
if [[ -n "$release" ]]; then
    out=".build/releases/$release"
    mkdir -p "$out"
    [[ ! -e "$out/TailRove.app" ]] || { echo "Already built $release. Preserve the original artifact." >&2; exit 1; }
    mv "$app" "$out/"
    echo "Built $out/TailRove.app without replacing the development viewer"
    exit 0
fi
installed=.build/TailRove.app
baseline=$installed
if [[ ! -d "$baseline" ]]; then baseline=.build/TailRemoteClient.app; fi
if [[ -d "$baseline" ]]; then
    old=$(/usr/bin/codesign -d -r- "$baseline" 2>&1 | sed -n 's/^designated => //p')
    if [[ -n "$old" ]] && ! /usr/bin/codesign --verify -R="$old" "$app" 2>/dev/null; then
        echo "The installed viewer has a different signing identity. Keeping that build." >&2
        echo "For an intentional identity change, move the old app aside first." >&2
        exit 1
    fi
fi
mkdir -p .build
rm -rf .build/TailRove.app
mv "$app" .build/
echo "Built .build/TailRove.app"
swiftc "${common[@]}" "${core_module[@]}" Sources/{Protocol,ViewerUpdate}.swift scripts/Install.swift -o "$work/install"
"$work/install" "$installed" "$requirement"
