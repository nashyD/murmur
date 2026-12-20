#!/bin/bash
# Creates a self-signed code-signing identity named "Murmur Local Signing" in
# your login keychain. Run it once.
#
# Why: macOS ties the Accessibility and Microphone permissions to who signed an
# app. An unsigned ("ad-hoc") build looks like a different app after every
# rebuild, so the permissions vanish each time. Signing every build with the
# same local identity keeps them. The identity never leaves this Mac and is
# trusted for nothing else.
#
#   ./scripts/make-signing-identity.sh
#
# Set MURMUR_KEYCHAIN to a keychain file to use that instead of the login
# keychain (the tests do this so they never touch the real one).
set -euo pipefail

NAME="Murmur Local Signing"
KEYCHAIN="${MURMUR_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$NAME"; then
  echo "'$NAME' already exists in $(basename "$KEYCHAIN"). Nothing to do."
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/identity.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF

# /usr/bin/openssl is LibreSSL, whose PKCS#12 output the keychain reads without
# the legacy-cipher flags a newer OpenSSL would need.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -config "$WORK/identity.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null

# The export password only protects the file for the seconds it exists.
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -name "$NAME" \
  -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -out "$WORK/identity.p12" -passout "pass:$PASS" 2>/dev/null

# -T names the one program allowed to use the key without asking.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "Created '$NAME'."
echo
echo "The first build will show one keychain prompt asking whether codesign may"
echo "use the key. Choose Always Allow and it will not ask again."
echo "Next: ./build.sh"
