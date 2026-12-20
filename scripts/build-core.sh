#!/usr/bin/env bash
# Builds the Rust core as a universal (Apple silicon + Intel) static library
# and generates the Swift bindings the Xcode project compiles.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/core"
OUT="$CORE/target/universal-release"
GEN="$ROOT/app/Generated"
TARGETS=(aarch64-apple-darwin x86_64-apple-darwin)

export MACOSX_DEPLOYMENT_TARGET=14.0
cd "$CORE"
for t in "${TARGETS[@]}"; do
  rustup target add "$t" >/dev/null
  cargo build --release --locked --lib --target "$t"
done

mkdir -p "$OUT"
lipo -create \
  "target/aarch64-apple-darwin/release/libtappo_core.a" \
  "target/x86_64-apple-darwin/release/libtappo_core.a" \
  -output "$OUT/libtappo_core.a"

rm -rf "$GEN" && mkdir -p "$GEN"
cargo run --release --locked --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/aarch64-apple-darwin/release/libtappo_core.a" \
  --language swift --out-dir "$GEN"
mv "$GEN/tappo_coreFFI.modulemap" "$GEN/module.modulemap"
echo "Core ready: $OUT/libtappo_core.a, bindings in $GEN"
