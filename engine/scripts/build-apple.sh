#!/usr/bin/env bash
# Build the engine for the Mac app, as Build/OpenScreeningEngine.xcframework. Package.swift links it.
#
# This build has no encryption of its own: the app lends it Apple's (src/system.rs). Needs Xcode and Rust.
set -euo pipefail
cd "$(dirname "$0")/.."
TARGET=aarch64-apple-darwin
LIB=libopenscreening.a
die() { printf '\033[1;31m✗ %s\033[0m\n' "$1" >&2; exit 1; }

xcodebuild -version >/dev/null 2>&1 || die "Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app"
command -v cargo >/dev/null || die "Install Rust first: https://rustup.rs"

export MACOSX_DEPLOYMENT_TARGET=15.0
# Error messages name source files: without the folders of this Mac.
export RUSTFLAGS="--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$PWD=engine"
own=$(cargo tree --quiet --locked --no-default-features --edges normal --prefix none | grep -E '^(ring|aws-lc|aes|sha2|rustls|openssl)' || true)
[ -z "$own" ] || die "The Mac app must not contain encryption of its own: $own"
cargo rustc --quiet --release --locked --lib --crate-type staticlib --no-default-features --target $TARGET

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/headers"
cp include/openscreening.h "$work/headers/"
printf 'module OpenScreeningEngine {\n    header "openscreening.h"\n    export *\n}\n' >"$work/headers/module.modulemap"

# Only the engine's own functions leave the library, so that it never clashes with another one written in Rust.
printf '_screening_*\n' >"$work/exports.txt"
ld -r -arch arm64 -platform_version macos 15.0 15.0 -exported_symbols_list "$work/exports.txt" -all_load "target/$TARGET/release/$LIB" -o "$work/engine.o"
libtool -static -o "$work/$LIB" "$work/engine.o"

rm -rf Build/OpenScreeningEngine.xcframework
xcodebuild -create-xcframework -library "$work/$LIB" -headers "$work/headers" -output Build/OpenScreeningEngine.xcframework >/dev/null
printf '\033[1;32m✓ engine/Build/OpenScreeningEngine.xcframework\033[0m\n'
