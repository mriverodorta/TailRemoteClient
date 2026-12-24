#!/bin/bash
# Only --setup may create a key. Builds must never silently rotate identities.
set -euo pipefail
umask 077
name="TailRemote Client Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

identity() {
    /usr/bin/security find-identity -p codesigning "$keychain" |
        awk -F'"' -v name="$name" '$2 == name { split($1, a, " "); print a[2] }' |
        sort -u
}

create_identity() {
    if /usr/bin/security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
        echo "A matching certificate already exists. Check its private key in Keychain Access." >&2
        exit 1
    fi
    work=$(mktemp -d /private/tmp/TailRemoteClient-signing.XXXXXXXX)
    trap 'rm -rf "$work"' EXIT
    cat > "$work/openssl.cnf" <<EOF
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = $name
[signing]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
    /usr/bin/openssl req -new -x509 -sha256 -days 3650 -newkey rsa:3072 -nodes \
        -config "$work/openssl.cnf" -keyout "$work/key.pem" -out "$work/cert.pem"
    # Import only into the login Keychain, with a non-exportable private key.
    # No certificate authority or system trust setting is installed.
    cat "$work/cert.pem" >> "$work/key.pem"
    /usr/bin/security import "$work/key.pem" -k "$keychain" -f pemseq \
        -x -T /usr/bin/codesign >&2
    rm "$work/key.pem"
}

hash=$(identity)
if [[ -z "$hash" && "${1:-}" == --setup ]]; then
    create_identity
    hash=$(identity)
fi
if [[ ! "$hash" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Expected one '$name' identity in the login Keychain." >&2
    echo "For initial setup, run scripts/local-signing.sh --setup." >&2
    exit 1
fi
if [[ "${1:-}" == --setup ]]; then
    echo "Ready to sign with $name."
else
    printf '%s\n' "$hash"
fi
