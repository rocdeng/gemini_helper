#!/usr/bin/env bash
set -euo pipefail

IDENTITY="Gemini Helper Local Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$IDENTITY\""; then
  printf '固定签名身份：%s\n' "$IDENTITY"
  exit 0
fi

WORK="$(mktemp -d /private/tmp/gemini-helper-signing.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
PASSWORD="$(openssl rand -hex 24)"

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$WORK/identity.key" \
  -out "$WORK/identity.crt" \
  -days 3650 \
  -subj "/CN=$IDENTITY/O=Gemini Helper Local Development" \
  -addext "keyUsage=digitalSignature" \
  -addext "extendedKeyUsage=codeSigning" \
  -addext "basicConstraints=critical,CA:false" \
  >/dev/null 2>&1

openssl pkcs12 -export -legacy \
  -out "$WORK/identity.p12" \
  -inkey "$WORK/identity.key" \
  -in "$WORK/identity.crt" \
  -passout "pass:$PASSWORD" \
  >/dev/null 2>&1

security import "$WORK/identity.p12" \
  -k "$KEYCHAIN" \
  -P "$PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security \
  >/dev/null
security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/identity.crt" >/dev/null

if ! security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$IDENTITY\""; then
  printf '固定签名身份创建失败：%s\n' "$IDENTITY" >&2
  exit 1
fi
printf '固定签名身份：%s\n' "$IDENTITY"
