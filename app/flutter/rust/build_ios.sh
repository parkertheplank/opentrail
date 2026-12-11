#!/bin/sh
# Manual iOS build of the Rust bridge library (for a Mac; not used by the
# normal `flutter build ios`, which cargokit drives automatically — see
# README.md). Produces one universal static library for device and
# simulator slices via lipo.
#
# Prerequisite on the Mac:
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
set -eu

cd "$(dirname "$0")"
OUT="build/ios"
mkdir -p "$OUT"

build() {
    cargo build --release --target "$1"
    cp "target/$1/release/librust_lib_opentrail.a" "$OUT/librust_lib_opentrail-$1.a"
}

build aarch64-apple-ios          # device
build aarch64-apple-ios-sim      # Apple Silicon simulator
build x86_64-apple-ios           # Intel simulator

lipo -create \
    "$OUT/librust_lib_opentrail-aarch64-apple-ios.a" \
    "$OUT/librust_lib_opentrail-aarch64-apple-ios-sim.a" \
    "$OUT/librust_lib_opentrail-x86_64-apple-ios.a" \
    -output "$OUT/librust_lib_opentrail_universal.a"

echo "Wrote $OUT/librust_lib_opentrail_universal.a"
