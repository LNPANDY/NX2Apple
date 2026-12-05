#!/bin/bash
# Builds the library for the Mac, iPhone and the Simulator into p2p/apple: NXP2PFFI.xcframework, dynamic frameworks (a
# static library carries every dependency's code, some 150 MB a platform), and its Swift bindings, which the P2PKit package
# there wraps. Needs Xcode and rustup. P2P_PROFILE=ci builds the same code faster and bigger, for tests (Cargo.toml).
set -euo pipefail
cd "$(dirname "$0")"
out=apple
profile=${P2P_PROFILE:-release}
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
builds="aarch64-apple-darwin:macos aarch64-apple-ios:ios aarch64-apple-ios-sim:ios-sim"
for build in $builds; do
  rustup target add "${build%%:*}" >/dev/null
  cargo build --locked --profile "$profile" --lib --target "${build%%:*}"
done
rm -rf "$out/NXP2PFFI.xcframework" "$out/Sources/P2PKit/nxp2p.swift" "$out/build"
cargo run --locked --features bindgen --bin uniffi-bindgen -- generate \
  --library "target/aarch64-apple-darwin/$profile/libnxp2p.dylib" --language swift --out-dir "$out/build/bindings"
mkdir -p "$out/Sources/P2PKit"
mv "$out/build/bindings/P2PKit.swift" "$out/Sources/P2PKit/nxp2p.swift"

plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>NXP2PFFI</string>
  <key>CFBundleIdentifier</key><string>io.github.lumysia.nx2apple-online.p2p</string>
  <key>CFBundleName</key><string>NXP2PFFI</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>$1</key><string>$2</string>
</dict></plist>
PLIST
}

args=()
for build in $builds; do
  target=${build%%:*} platform=${build##*:}
  fw="$out/build/$platform/NXP2PFFI.framework"
  if [ "$platform" = macos ]; then
    root="$fw/Versions/A"
    mkdir -p "$root/Headers" "$root/Modules" "$root/Resources"
    plist LSMinimumSystemVersion 13.0 > "$root/Resources/Info.plist"
    ln -s A "$fw/Versions/Current"
    for link in NXP2PFFI Headers Modules Resources; do ln -s "Versions/Current/$link" "$fw/$link"; done
    install=@rpath/NXP2PFFI.framework/Versions/A/NXP2PFFI
  else
    root="$fw"
    mkdir -p "$root/Headers" "$root/Modules"
    plist MinimumOSVersion 17.0 > "$root/Info.plist"
    install=@rpath/NXP2PFFI.framework/NXP2PFFI
  fi
  cp "target/$target/$profile/libnxp2p.dylib" "$root/NXP2PFFI"
  install_name_tool -id "$install" "$root/NXP2PFFI"
  cp "$out/build/bindings/NXP2PFFI.h" "$root/Headers/"
  printf 'framework module NXP2PFFI {\n    umbrella header "NXP2PFFI.h"\n    export *\n}\n' > "$root/Modules/module.modulemap"
  args+=(-framework "$fw")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out/NXP2PFFI.xcframework" >/dev/null
rm -rf "$out/build"
