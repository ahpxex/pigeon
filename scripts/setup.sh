#!/bin/zsh
# One-shot environment setup for a fresh checkout of Pigeon:
# clones Ghostty, fetches its zig dependencies, builds GhosttyKit and
# libghostty-vt (the phone app's terminal core),
# and generates the Xcode project.
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Local proxy (only on the dev machine; export PIGEON_USE_PROXY=1 there).
if [ "${PIGEON_USE_PROXY:-0}" = "1" ]; then
  export http_proxy=http://127.0.0.1:7890
  export https_proxy=http://127.0.0.1:7890
  export no_proxy=localhost,127.0.0.1,::1
fi

# Pinned versions (GHOSTTY_TAG, ZIG_VERSION, ZIG).
. "$ROOT/scripts/toolchain.env"
ZIG_SERIES="${ZIG_VERSION%.*}"

# Toolchain checks
if [ ! -x "$ZIG" ] || [ "$("$ZIG" version | cut -d. -f1-2)" != "$ZIG_SERIES" ]; then
  echo "zig $ZIG_SERIES.x missing at $ZIG: brew install zig (ghostty $GHOSTTY_TAG requires $ZIG_SERIES)" >&2
  exit 1
fi
if ! command -v xcodegen >/dev/null; then
  echo "xcodegen missing: brew install xcodegen" >&2
  exit 1
fi
if ! metal_toolchain_ok; then
  echo "Metal toolchain missing: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

# Ghostty source, pinned to the release Pigeon builds against.
if [ ! -d "$ROOT/vendor/ghostty" ]; then
  git clone --depth 1 --branch "$GHOSTTY_TAG" \
    https://github.com/ghostty-org/ghostty.git "$ROOT/vendor/ghostty"
fi
# An existing checkout at another tag (left over from before an upgrade)
# would build the wrong Ghostty against headers Pigeon doesn't expect.
CHECKED_OUT="$(git -C "$ROOT/vendor/ghostty" describe --tags --exact-match HEAD 2>/dev/null || echo "an untagged commit")"
if [ "$CHECKED_OUT" != "$GHOSTTY_TAG" ]; then
  echo "vendor/ghostty is at $CHECKED_OUT, Pigeon needs $GHOSTTY_TAG." >&2
  echo "vendor/ is generated: remove vendor/ghostty and run scripts/setup.sh again." >&2
  exit 1
fi

# Pigeon-local kernel patches (patches/*.patch), applied in filename order and
# skipped when already applied. What each changes and why: CLAUDE.md (patches/)
# and the comments the patch adds.
for patch in "$ROOT"/patches/*.patch; do
  [ -e "$patch" ] || continue
  if ! git -C "$ROOT/vendor/ghostty" apply --check "$patch" 2>/dev/null; then
    if git -C "$ROOT/vendor/ghostty" apply --reverse --check "$patch" 2>/dev/null; then
      continue  # already applied
    fi
    echo "patch does not apply cleanly: $patch" >&2
    exit 1
  fi
  git -C "$ROOT/vendor/ghostty" apply "$patch"
  echo "applied: $patch"
done

"$ROOT/scripts/fetch-ghostty-deps.sh"
"$ROOT/scripts/build-ghostty.sh"
"$ROOT/scripts/build-ghostty-vt.sh"

cd "$ROOT" && xcodegen generate

echo ""
echo "Setup complete. Build with:"
echo "  xcodebuild -project Pigeon.xcodeproj -scheme Pigeon -derivedDataPath build build"
