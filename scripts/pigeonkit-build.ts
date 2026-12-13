// Builds a Packages/PigeonKit test tool (mirror-check, link-check) for the
// e2e scripts and returns its path.
//
// SwiftPM doesn't notice when a binary target's library changes: after
// scripts/build-ghostty-vt.sh rebuilds libghostty-vt, `swift build` says
// the product is up to date and keeps the one linked against the old VT
// core, so a kernel fix (or a kernel regression) would never reach the
// tests. A product older than the library is removed first, which makes
// SwiftPM link it again.
import { $ } from "bun";
import { existsSync, statSync, unlinkSync } from "node:fs";

const ROOT = new URL("..", import.meta.url).pathname;
export const KIT = `${ROOT}Packages/PigeonKit`;
const LIBRARY = `${ROOT}vendor/ghostty-vt-out/lib/ghostty-vt.xcframework/macos-arm64_x86_64/libghostty-vt.a`;

export async function buildKitProduct(product: string): Promise<string> {
  if (!existsSync(LIBRARY)) {
    console.error(`missing ${LIBRARY}: run scripts/build-ghostty-vt.sh`);
    process.exit(1);
  }
  const binary = `${KIT}/.build/debug/${product}`;
  if (existsSync(binary) && statSync(binary).mtimeMs < statSync(LIBRARY).mtimeMs) {
    unlinkSync(binary);
  }
  await $`/usr/bin/swift build --package-path ${KIT} --product ${product}`.quiet();
  return binary;
}
