#!/usr/bin/env bun
// Builds the iPhone app for TestFlight: a Release archive for devices,
// checked, then exported and uploaded to App Store Connect.
//
//   bun scripts/ios-testflight.ts --check          # unsigned archive + checks; nothing leaves this Mac
//   bun scripts/ios-testflight.ts                  # archive, sign, upload
//   bun scripts/ios-testflight.ts --version 0.6.0 --build 412
//
// Version: the Mac release this phone build goes with (default: the
// newest v* tag reachable from HEAD). The phone refuses — and is refused
// by — a Mac whose kernel version (tag + patches/ fingerprint) differs,
// so a TestFlight build only works with Macs built from the same
// patches; any Mac release that changes patches/ or the Ghostty tag
// needs a new phone build. Build number: the commit count of HEAD
// (grows with main; App Store Connect refuses a number twice per
// version — pass --build to upload the same commit again).
//
// Signing and upload use the account signed into Xcode (automatic
// signing, -allowProvisioningUpdates). Or an App Store Connect API key:
// PIGEON_ASC_KEY (path to the .p8), PIGEON_ASC_KEY_ID, PIGEON_ASC_ISSUER.
// The app record (bundle id dev.ahpx.pigeon.mobile) must already exist
// in App Store Connect; uploads can't create it.
import { $ } from "bun";
import { closeSync, existsSync, mkdirSync, openSync, readdirSync, rmSync } from "node:fs";

const ROOT = new URL("..", import.meta.url).pathname.replace(/\/$/, "");
const TEAM = "L7GVXT64TV";
const OUT = `${ROOT}/ios/build/release`;
const ARCHIVE = `${OUT}/Pigeon.xcarchive`;
const VT = `${ROOT}/vendor/ghostty-vt-out/lib/ghostty-vt.xcframework/ios-arm64`;

const die = (message: string): never => {
  console.error(`error: ${message}`);
  process.exit(1);
};
const log = (message: string) => console.log(`==> ${message}`);
/// Runs a tool with its output (both streams) in a log file; its exit code.
async function logged(argv: string[], path: string): Promise<number> {
  const fd = openSync(path, "w");
  try {
    return await Bun.spawn(argv, { cwd: ROOT, stdout: fd, stderr: fd }).exited;
  } finally {
    closeSync(fd);
  }
}

// MARK: Arguments
const args = process.argv.slice(2);
let check = false;
let version = "";
let build = "";
for (let i = 0; i < args.length; i++) {
  switch (args[i]) {
    case "--check": check = true; break;
    case "--version": version = args[++i] ?? die("--version needs a value"); break;
    case "--build": build = args[++i] ?? die("--build needs a value"); break;
    default: die(`unknown argument ${args[i]} (see the head of this script)`);
  }
}
if (!version) {
  const tag = (await $`git -C ${ROOT} describe --tags --abbrev=0 --match ${"v*"}`.nothrow().quiet().text()).trim();
  version = tag.replace(/^v/, "") || die("no v* tag reachable from HEAD: pass --version");
}
if (!build) build = (await $`git -C ${ROOT} rev-list --count HEAD`.text()).trim();
if (!/^\d+\.\d+\.\d+$/.test(version)) die(`version must be X.Y.Z, not ${version}`);
if (!/^\d+$/.test(build)) die(`build must be a number, not ${build}`);

const dirty = (await $`git -C ${ROOT} status --porcelain`.text()).trim();
if (dirty && !check) die("the working tree has uncommitted changes: commit them first, so the build matches a commit");

// MARK: The kernel
// The phone's VT core has to be the kernel the Mac is built with: the
// handshake compares the two version strings.
const kernel = (await $`bash -c ${'. scripts/toolchain.env && ghostty_patches_applied "$1" && ghostty_kernel_version "$1"'} _ ${ROOT}`
  .cwd(ROOT).nothrow().quiet().text()).trim();
if (!/^\d+\.\d+\.\d+\+pigeon\.[0-9a-f]{12}$/.test(kernel)) {
  die("couldn't work out the kernel version (are all patches/ applied in vendor/ghostty?)");
}
const library = existsSync(VT) ? readdirSync(VT).find((name) => name.endsWith(".a")) : undefined;
if (!library) die(`missing ${VT}: run scripts/build-ghostty-vt.sh`);
const builtWith = new Set(
  (await $`strings -a ${`${VT}/${library}`}`.quiet().text()).match(/\d+\.\d+\.\d+\+pigeon\.[0-9a-f]{12}/g) ?? []);
if (!builtWith.has(kernel)) {
  die(`libghostty-vt was built as ${[...builtWith].join(", ") || "an unknown version"}, not ${kernel}: run scripts/build-ghostty-vt.sh`);
}
log(`kernel ${kernel}`);

// MARK: Archive
// Fresh derived data every time, like scripts/release.sh: SwiftPM doesn't
// notice a rebuilt binary target, and a stale build could link the old
// kernel.
log(`archiving Pigeon ${version} (${build}) for iPhone${check ? ", unsigned" : ""}`);
rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });
await $`xcodegen generate --quiet --spec ios/project.yml`.cwd(ROOT);
const signing = check ? ["CODE_SIGNING_ALLOWED=NO"] : ["-allowProvisioningUpdates", ...authentication()];
const archived = await logged([
  "xcodebuild", "archive", "-project", "ios/PigeonMobile.xcodeproj", "-scheme", "PigeonMobile",
  "-configuration", "Release", "-destination", "generic/platform=iOS",
  "-archivePath", ARCHIVE, "-derivedDataPath", `${OUT}/derived`,
  `MARKETING_VERSION=${version}`, `CURRENT_PROJECT_VERSION=${build}`, ...signing,
], `${OUT}/archive.log`);
if (archived !== 0) {
  await $`grep -E "error:|ARCHIVE FAILED" ${OUT}/archive.log | head -20`.nothrow();
  die(`archive failed (full log: ${OUT}/archive.log)`);
}

// MARK: Checks
const app = `${ARCHIVE}/Products/Applications/Pigeon.app`;
const plist = async (key: string) =>
  (await $`/usr/libexec/PlistBuddy -c ${`Print ${key}`} ${`${app}/Info.plist`}`.quiet().text()).trim();
const binary = await $`strings -a ${`${app}/Pigeon`}`.quiet().text();
const checks: [string, boolean][] = [
  [`version ${version} (${build})`, (await plist("CFBundleShortVersionString")) === version && (await plist("CFBundleVersion")) === build],
  [`kernel ${kernel} linked`, binary.includes(kernel)],
  ["privacy manifest in the bundle", existsSync(`${app}/PrivacyInfo.xcprivacy`)],
  ["no test automation in Release", !binary.includes("dev.ahpx.pigeon.mobile.automation")],
];
for (const [name, ok] of checks) console.log(`${ok ? "ok  " : "FAIL"} ${name}`);
if (checks.some(([, ok]) => !ok)) die("the archive failed its checks");
if (check) {
  log(`checked: ${ARCHIVE} (unsigned; nothing was uploaded)`);
  process.exit(0);
}

// MARK: Upload
log("exporting and uploading to App Store Connect");
const options = `${OUT}/ExportOptions.plist`;
await Bun.write(options, `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>${TEAM}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
`);
const exported = await logged([
  "xcodebuild", "-exportArchive", "-archivePath", ARCHIVE, "-exportOptionsPlist", options,
  "-exportPath", `${OUT}/export`, "-allowProvisioningUpdates", ...authentication(),
], `${OUT}/export.log`);
if (exported !== 0) {
  await $`grep -iE "error|failed" ${OUT}/export.log | head -20`.nothrow();
  die(`export/upload failed (full log: ${OUT}/export.log)`);
}
log(`uploaded Pigeon ${version} (${build}): App Store Connect processes it for a few minutes before TestFlight shows it`);

function authentication(): string[] {
  const { PIGEON_ASC_KEY: key, PIGEON_ASC_KEY_ID: id, PIGEON_ASC_ISSUER: issuer } = process.env;
  if (!key) return [];
  if (!existsSync(key)) die(`PIGEON_ASC_KEY not found: ${key}`);
  if (!id || !issuer) die("PIGEON_ASC_KEY needs PIGEON_ASC_KEY_ID and PIGEON_ASC_ISSUER");
  return ["-authenticationKeyPath", key, "-authenticationKeyID", id!, "-authenticationKeyIssuerID", issuer!];
}
