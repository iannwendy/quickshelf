#!/usr/bin/env bash
set -euo pipefail

# Creates a local self-signed Code Signing certificate in the user's login Keychain
# so macOS TCC preserves Full Disk Access / folder permissions across local rebuilds.

CERT_NAME="${QUICKSHELF_SIGN_IDENTITY:-QuickShelf Local Code Signing}"
LOGIN_KC="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -F "\"$CERT_NAME\"" >/dev/null 2>&1; then
  echo "Local signing certificate already installed and trusted: $CERT_NAME"
  security find-identity -v -p codesigning
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/quickshelf-cert.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
chmod 700 "$TMP_DIR"

cat > "$TMP_DIR/openssl.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_distinguished_name
x509_extensions    = v3_codesign
prompt             = no

[ req_distinguished_name ]
CN = ${CERT_NAME}
O  = QuickShelf Local Dev

[ v3_codesign ]
basicConstraints     = critical, CA:FALSE
keyUsage             = critical, digitalSignature
extendedKeyUsage     = critical, codeSigning
subjectKeyIdentifier = hash
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/openssl.cnf" 2>/dev/null

P12_PASS="$(openssl rand -hex 16)"
openssl pkcs12 -export \
  -legacy \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/identity.p12" \
  -passout "pass:$P12_PASS" 2>/dev/null || \
openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/identity.p12" \
  -passout "pass:$P12_PASS" 2>/dev/null

security import "$TMP_DIR/identity.p12" \
  -k "$LOGIN_KC" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

security add-trusted-cert -p codeSign -k "$LOGIN_KC" "$TMP_DIR/cert.pem"

echo "Installed and trusted local code signing identity:"
security find-identity -v -p codesigning
