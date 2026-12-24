#!/bin/bash
# Never allow a missing release identity to fall back to a developer's local key.
set -euo pipefail
name="TailRemote Client Release Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"
hash=$(/usr/bin/security find-identity -p codesigning "$keychain" |
    awk -F'"' -v name="$name" '$2 == name { split($1, a, " "); print a[2] }' | sort -u)
if [[ ! "$hash" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Expected one '$name' identity in the login Keychain. Check the release backup." >&2
    exit 1
fi
printf '%s\n' "$hash"
