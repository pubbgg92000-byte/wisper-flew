#!/bin/zsh
# Creates a self-signed code-signing identity named "OpenFlow Local Code Signing" in your
# login keychain. build-app.sh uses it automatically, so rebuilt copies of OpenFlow keep the
# same signature and macOS keeps their Accessibility / Input Monitoring / Keychain grants.
#
# Only needed if you do NOT already have an "Apple Development" or "Developer ID" identity
# (check with: security find-identity -v -p codesigning).
#
# The certificate is only used to sign your local build; it is not trusted for anything else.
set -euo pipefail

NAME="OpenFlow Local Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning | grep -q "\"$NAME\""; then
  echo "\"$NAME\" already exists."; exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)

cat > "$WORK/cert.cnf" <<CNF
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

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$NAME" -out "$WORK/identity.p12" -passout "pass:$PASS"

# -T lets codesign use the key without a Keychain prompt.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign
echo "Created \"$NAME\". Rebuild with ./scripts/install.sh, then re-grant OpenFlow's permissions once."
echo "If codesign still asks for Keychain access, click \"Always Allow\"."
