#!/bin/bash
# Creates a self-signed code-signing identity in a separate keychain so local builds keep the
# same signature (macOS ties the audio capture permission to it). Idempotent.
# The keychain password is random and stored in ~/.config/macaudiobridge (mode 600), so
# codesign never shows a password dialog. Nothing is added to the login keychain.
set -euo pipefail
NAME="MacAudioBridge Local Signing"
KC="$HOME/Library/Keychains/macaudiobridge-dev.keychain-db"
CFG="$HOME/.config/macaudiobridge"
PW_FILE="$CFG/dev-keychain-password"

mkdir -p "$CFG" && chmod 700 "$CFG"
if [ ! -f "$PW_FILE" ]; then
    (umask 077; openssl rand -hex 16 > "$PW_FILE")
fi
PW=$(cat "$PW_FILE")
if [ ! -f "$KC" ]; then
    security create-keychain -p "$PW" "$KC"
    security set-keychain-settings "$KC" # no auto-lock timeout
fi
security unlock-keychain -p "$PW" "$KC"

if security find-identity -p codesigning "$KC" | grep -q "$NAME"; then
    echo "Identity already present: $NAME"
else
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    cat > "$TMP/cfg" <<CFG
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CFG
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cfg" 2>/dev/null
    openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:tmp 2>/dev/null \
        || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:tmp
    security import "$TMP/id.p12" -k "$KC" -P tmp -T /usr/bin/codesign
    echo "Created: $NAME"
fi
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null

# codesign looks identities up in the user search list.
if ! security list-keychains -d user | grep -q "macaudiobridge-dev"; then
    EXISTING=$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')
    # shellcheck disable=SC2086
    security list-keychains -d user -s $EXISTING "$KC"
fi
security find-identity -p codesigning "$KC"
