#!/bin/sh
# Builds the library for the Mac, iPhone and the Simulator into p2p/apple: NXP2PFFI.xcframework and its Swift bindings,
# which the P2PKit package there wraps. Needs Xcode and rustup.
set -eu
cd "$(dirname "$0")"
targets="aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim"
rustup target add $targets >/dev/null
for target in $targets; do
  cargo build --locked --release --lib --target "$target"
done
out=apple
rm -rf "$out/NXP2PFFI.xcframework" "$out/Sources/P2PKit/nxp2p.swift" "$out/build"
cargo run --locked --features bindgen --bin uniffi-bindgen -- generate \
  --library target/aarch64-apple-darwin/release/libnxp2p.a --language swift --out-dir "$out/build"
mkdir -p "$out/build/headers" "$out/Sources/P2PKit"
mv "$out/build/nxp2pFFI.h" "$out/build/headers/"
mv "$out/build/nxp2pFFI.modulemap" "$out/build/headers/module.modulemap"
mv "$out/build/nxp2p.swift" "$out/Sources/P2PKit/"
args=""
for target in $targets; do
  args="$args -library target/$target/release/libnxp2p.a -headers $out/build/headers"
done
xcodebuild -create-xcframework $args -output "$out/NXP2PFFI.xcframework" >/dev/null
rm -rf "$out/build"
