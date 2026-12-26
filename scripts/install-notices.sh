#!/bin/bash
# Copy legal resources before signing. Also supports a fully offline CI check.
set -euo pipefail
[[ $# == 1 && -n $1 ]] || { echo 'Expected a Resources directory or --check' >&2; exit 2; }
destination=$1
root=$(cd "$(dirname "$0")/.." && pwd)
(
  cd "$root"
  shasum -a 256 --check --status Licensing/SHA256SUMS || { echo 'License resources changed. Review the notice manifest.' >&2; exit 1; }
  grep -Fqx 'expected=dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912' scripts/build.sh ||
    { echo 'Vendor changed. Review WebRTC notices.' >&2; exit 1; }
)
[[ $destination != --check ]] || exit 0
mkdir -p "$destination"
cp "$root/LICENSE" "$destination/LICENSE.txt"
cp "$root/Licensing/Third Party Notices.txt" "$destination/"
# Retain the original upstream WebRTC notice as a standalone resource too.
if [[ -e "$destination/WebRTC-LICENSE.txt" ]]; then
  [[ $(shasum -a 256 "$destination/WebRTC-LICENSE.txt" | cut -d' ' -f1) == ab00a482b6a3902e40211b43c5d0441962ea99b6cc7c25c0f243fa270b78d482 ]] ||
    { echo 'Unexpected WebRTC license' >&2; exit 1; }
else
  read -r offset size < <(awk -F '\t' '$1=="webrtc" {print $2, $3}' "$root/Licensing/Manifest.tsv")
  dd if="$root/Licensing/Third Party Notices.txt" of="$destination/WebRTC-LICENSE.txt" bs=1 skip="$offset" count="$size" 2>/dev/null
fi
