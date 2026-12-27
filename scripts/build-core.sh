#!/bin/bash
# Builds the Rust core for iPhone and simulator and generates its Swift interface.
# Run it once after cloning and again whenever something in core/ changes.
set -euo pipefail
cd "$(dirname "$0")/../core"

out=../ios/Generated
targets=(aarch64-apple-ios aarch64-apple-ios-sim)
export IPHONEOS_DEPLOYMENT_TARGET=17.0

rustup target add "${targets[@]}"
for target in "${targets[@]}"; do
  cargo build --locked --release --lib --target "$target"
done

rm -rf "$out" && mkdir -p "$out/headers/oura_app_coreFFI"
cargo run --locked --features bindgen --bin uniffi-bindgen -- generate \
  --language swift --out-dir "$out" \
  target/aarch64-apple-ios/release/liboura_app_core.a

# In its own folder, so the module map cannot clash with another library's. Clang only looks in a
# folder that has the module's name.
mv "$out"/*.h "$out/headers/oura_app_coreFFI/"
mv "$out"/*.modulemap "$out/headers/oura_app_coreFFI/module.modulemap"
frameworks=()
for target in "${targets[@]}"; do
  frameworks+=(-library "target/$target/release/liboura_app_core.a" -headers "$out/headers")
done
xcodebuild -create-xcframework "${frameworks[@]}" -output "$out/OuraCore.xcframework"
rm -r "$out/headers"
