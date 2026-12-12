#!/bin/zsh
# Build GhosttyKit.xcframework (libghostty) from vendor/ghostty.
#
# Prerequisites:
#   - zig 0.17.x:            brew install zig
#   - Metal toolchain:       xcodebuild -downloadComponent MetalToolchain
#   - Ghostty source:        scripts/setup.sh (clone + deps)
#
# Usage:
#   scripts/build-ghostty.sh            # native arch (fast, day-to-day dev)
#   scripts/build-ghostty.sh universal  # arm64 + x86_64 (release)
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/toolchain.env"
export ZIG_GLOBAL_CACHE_DIR="$ROOT/vendor/zig-cache"

TARGET="${1:-native}"

# Check before zig runs: the xcframework step clears the previous
# GhosttyKit.xcframework before the shaders compile, so a missing Metal
# Toolchain would otherwise leave no library at all.
if ! metal_toolchain_ok; then
  echo "Metal toolchain missing: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

cd "$ROOT/vendor/ghostty"
"$ZIG" build \
  -Doptimize=ReleaseFast \
  -Demit-themes=false \
  -Demit-macos-app=false \
  -Dxcframework-target="$TARGET"

echo "OK: vendor/ghostty/macos/GhosttyKit.xcframework"
echo "OK: vendor/ghostty/zig-out/share (bundled resources)"
