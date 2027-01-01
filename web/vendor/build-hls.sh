#!/bin/sh
# Builds hls.min.js from the source of hls.js, without its own AES: our pages only use the browser's (Web Crypto).
# web/vendor/build-hls.sh    Needs git and Node.
set -eu
VERSION=1.7.5
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone --quiet --depth 1 --branch "v$VERSION" https://github.com/video-dev/hls.js "$work/hls" 2>/dev/null
cd "$work/hls"
aes=src/crypt/aes-decryptor.ts
# What comes before the class only removes padding, and stays.
sed '/^export default class AESDecryptor/,$d' "$aes" > "$work/aes.ts"
cat >> "$work/aes.ts" <<'TS'
export default class AESDecryptor {
  expandKey(key: ArrayBuffer) {}

  decrypt(data: ArrayBuffer, offset: number, iv: ArrayBuffer): ArrayBuffer {
    throw new Error('This build of hls.js only decrypts with Web Crypto');
  }
}
TS
cp "$work/aes.ts" "$aes"
npm pkg set version="$VERSION"
npm ci --ignore-scripts --no-audit --no-fund --silent
npx rollup --config --configType fullMin --silent
if grep -q invSBox dist/hls.min.js; then echo "The AES is still in there" >&2; exit 1; fi
cp dist/hls.min.js "$here/hls.min.js"
