#!/bin/zsh
# Build libghostty-vt (Ghostty's VT core, without the renderer or app
# runtime) as an xcframework for the iPhone app and the Mac-side mirror
# tests: vendor/ghostty-vt-out/lib/ghostty-vt.xcframework with iOS, iOS
# simulator and macOS slices. The phone mirrors a Mac terminal by restoring
# its snapshots into this same core, so both sides parse identically.
#
# Same source tree, toolchain and dependencies as scripts/build-ghostty.sh,
# but a separate install prefix: it never touches GhosttyKit.xcframework.
#
# Usage:
#   scripts/build-ghostty-vt.sh
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/toolchain.env"
export ZIG_GLOBAL_CACHE_DIR="$ROOT/vendor/zig-cache"

if [ $# -gt 0 ]; then
  echo "usage: scripts/build-ghostty-vt.sh (no arguments)" >&2
  exit 2
fi
# The iOS slices need the iOS SDK; without it zig silently builds only
# macOS, and the phone app would fail much later with a missing slice.
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "iOS SDK missing: install Xcode's iOS platform (Xcode → Settings → Components)" >&2
  exit 1
fi

ghostty_patches_applied "$ROOT" || exit 1
KERNEL_VERSION=$(ghostty_kernel_version "$ROOT")

cd "$ROOT/vendor/ghostty"
"$ZIG" build \
  -Doptimize=ReleaseFast \
  -Dlib-version-string="$KERNEL_VERSION" \
  -Demit-lib-vt \
  -Demit-xcframework=true \
  --prefix "$ROOT/vendor/ghostty-vt-out"

XCF="$ROOT/vendor/ghostty-vt-out/lib/ghostty-vt.xcframework"
for slice in ios-arm64 ios-arm64-simulator; do
  if [ ! -d "$XCF/$slice" ]; then
    echo "ghostty-vt.xcframework has no $slice slice" >&2
    exit 1
  fi
done
echo "OK: vendor/ghostty-vt-out/lib/ghostty-vt.xcframework"
