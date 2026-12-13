#!/bin/zsh
# Build GhosttyKit.xcframework (libghostty) from vendor/ghostty.
#
# Prerequisites:
#   - zig 0.17.x:            brew install zig
#   - Metal toolchain:       xcodebuild -downloadComponent MetalToolchain
#   - Ghostty source:        scripts/setup.sh (clone + deps)
#
# Usage:
#   scripts/build-ghostty.sh            # arm64 (Pigeon is Apple Silicon only)
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/toolchain.env"
export ZIG_GLOBAL_CACHE_DIR="$ROOT/vendor/zig-cache"

if [ $# -gt 0 ]; then
  echo "usage: scripts/build-ghostty.sh (no arguments; builds arm64)" >&2
  exit 2
fi
if [ "$(uname -m)" != "arm64" ]; then
  echo "Pigeon builds for Apple Silicon (arm64) only; this machine is $(uname -m)." >&2
  exit 1
fi

# Check before zig runs: the xcframework step clears the previous
# GhosttyKit.xcframework before the shaders compile, so a missing Metal
# Toolchain would otherwise leave no library at all.
if ! metal_toolchain_ok; then
  echo "Metal toolchain missing: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

ghostty_patches_applied "$ROOT" || exit 1
KERNEL_VERSION=$(ghostty_kernel_version "$ROOT")

cd "$ROOT/vendor/ghostty"
"$ZIG" build \
  -Doptimize=ReleaseFast \
  -Dversion-string="$KERNEL_VERSION" \
  -Demit-themes=false \
  -Demit-macos-app=false \
  -Dxcframework-target=native

echo "OK: vendor/ghostty/macos/GhosttyKit.xcframework"
echo "OK: vendor/ghostty/zig-out/share (bundled resources)"
