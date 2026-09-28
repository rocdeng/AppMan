#!/usr/bin/env bash
set -euo pipefail

identity="AppMan Local Code Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$keychain" | grep -Fq "\"$identity\""; then
  echo "固定签名身份已存在：$identity"
  exit 0
fi

temp_dir="$(mktemp -d /private/tmp/appman-signing.XXXXXX)"

cleanup() {
  if [[ -d "$temp_dir" ]]; then
    mkdir -p "$HOME/.Trash"
    mv "$temp_dir" "$HOME/.Trash/appman-signing-$(date +%Y%m%d-%H%M%S)"
  fi
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$temp_dir/appman.key" \
  -out "$temp_dir/appman.crt" \
  -days 3650 \
  -subj "/CN=$identity/O=AppMan Local Development" \
  -addext "keyUsage=digitalSignature" \
  -addext "extendedKeyUsage=codeSigning" \
  -addext "basicConstraints=critical,CA:false" \
  >/dev/null 2>&1

openssl pkcs12 -export -legacy \
  -out "$temp_dir/appman.p12" \
  -inkey "$temp_dir/appman.key" \
  -in "$temp_dir/appman.crt" \
  -passout pass:appman \
  >/dev/null 2>&1

security import "$temp_dir/appman.p12" \
  -k "$keychain" \
  -P appman \
  -T /usr/bin/codesign \
  -T /usr/bin/security \
  >/dev/null
security add-trusted-cert -d -r trustRoot -p codeSign -k "$keychain" "$temp_dir/appman.crt"

if ! security find-identity -v -p codesigning "$keychain" | grep -Fq "\"$identity\""; then
  echo "固定签名身份创建失败：$identity" >&2
  exit 1
fi

echo "固定签名身份已创建：$identity"
