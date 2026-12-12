#!/usr/bin/env bun
// End-to-end test for the Git sheet (⇧⌘G, or ⌘G from the terminal), against a running dev instance
// (`scripts/pigeonctl launch`). Builds a scratch repository, opens the
// sheet on it through the driver and drives the same model methods the
// sheet's buttons call: status, line counts, history, diffs, stage,
// unstage, discard, stage all, commit.
//
//   bun scripts/git-e2e.ts
//
// Touches nothing outside its scratch directory (no file goes to the
// Trash: only tracked edits are discarded).

import { $ } from "bun";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const DRIVER = `http://127.0.0.1:${process.env.PIGEON_DRIVER_PORT ?? "8790"}`;

let failures = 0;
const check = (name: string, ok: boolean, detail = "") => {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${!ok && detail ? `\n     ${detail}` : ""}`);
  if (!ok) failures++;
};

const driver = async (method: string, path: string, body?: unknown) => {
  const response = await fetch(DRIVER + path, {
    method,
    body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
  const text = await response.text();
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
};

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

async function until<T>(what: string, probe: () => Promise<T | undefined>, ms = 8000): Promise<T> {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    const value = await probe();
    if (value !== undefined) return value;
    await sleep(150);
  }
  throw new Error(`timed out waiting for ${what}`);
}

type Row = { path: string; additions: number; deletions: number };
type State = {
  open: boolean;
  repo: string;
  branch?: string;
  staged: Row[];
  unstaged: Row[];
  commits: string[];
  selectedPath?: string;
  patchHunks: number;
  error?: string;
  refreshes: number;
};

const state = () => driver("GET", "/git/state") as Promise<State>;

/// Run an action, then wait for the refresh it triggers.
async function act(path: string, body?: unknown): Promise<State> {
  const before = (await state()).refreshes;
  const result = await driver("POST", path, body ?? {});
  if (result?.ok !== true) throw new Error(`${path} failed: ${JSON.stringify(result)}`);
  return until(`refresh after ${path}`, async () => {
    const s = await state();
    return s.refreshes > before ? s : undefined;
  });
}

const paths = (rows: Row[]) => rows.map((r) => r.path).sort();
const row = (rows: Row[], path: string) => rows.find((r) => r.path === path);

// --- setup ---------------------------------------------------------------

if (typeof (await driver("GET", "/git/state").catch(() => null)) !== "object") {
  console.error("Pigeon dev instance not reachable — run scripts/pigeonctl launch first");
  process.exit(2);
}
await driver("POST", "/git/close");

const repo = mkdtempSync(join(tmpdir(), "pigeon-git-e2e-"));
const git = (...args: string[]) =>
  $`git -C ${repo} -c user.name=e2e -c user.email=e2e@example.invalid ${args}`.quiet();
await git("init", "-q", "-b", "main");
writeFileSync(join(repo, "one.txt"), "a\nb\nc\n");
await git("add", "one.txt");
await git("commit", "-qm", "first");
writeFileSync(join(repo, "two.txt"), "x\n");
await git("add", "two.txt");
await git("commit", "-qm", "second");
// Unstaged edit (b→B, +d), a staged new file, an untracked file.
writeFileSync(join(repo, "one.txt"), "a\nB\nc\nd\n");
writeFileSync(join(repo, "three.txt"), "staged\n");
await git("add", "three.txt");
writeFileSync(join(repo, "untracked.txt"), "new\n");

const tab = await driver("POST", "/tabs/new");
await sleep(1000);
await driver("POST", "/input/text", `cd ${repo}`);
await driver("POST", "/input/key", { key: "enter" });
await sleep(800);

// --- tests ---------------------------------------------------------------

await driver("POST", "/git/open");
let s = await until("sheet loaded", async () => {
  const s = await state();
  return s.open && s.refreshes > 0 ? s : undefined;
});

check("opens on the tab's repository", s.repo.endsWith(repo.split("/").pop()!), s.repo);
check("branch", s.branch === "main", String(s.branch));
check("no error", !s.error, String(s.error));
check("staged rows", JSON.stringify(paths(s.staged)) === '["three.txt"]', JSON.stringify(s.staged));
check(
  "unstaged rows (edit + untracked)",
  JSON.stringify(paths(s.unstaged)) === '["one.txt","untracked.txt"]',
  JSON.stringify(s.unstaged),
);
const one = row(s.unstaged, "one.txt");
check("line counts for the edit (+2 −1)", one?.additions === 2 && one?.deletions === 1, JSON.stringify(one));
check("line counts for the staged file (+1)", row(s.staged, "three.txt")?.additions === 1);
check("history newest first", JSON.stringify(s.commits) === '["second","first"]', JSON.stringify(s.commits));

await driver("POST", "/git/select", { path: "one.txt", side: "workingTree" });
s = await until("diff loaded", async () => {
  const s = await state();
  return s.patchHunks > 0 ? s : undefined;
});
check("selecting a row loads its diff", s.selectedPath === "one.txt" && s.patchHunks > 0);

await driver("POST", "/git/selectCommit", { index: 1 });
s = await until("commit diff", async () => {
  const s = await state();
  return s.patchHunks > 0 && !s.selectedPath ? s : undefined;
});
check("selecting a commit loads its diff", s.patchHunks > 0);

s = await act("/git/stage", { path: "one.txt" });
check("stage moves the edit to staged", paths(s.staged).includes("one.txt") && !paths(s.unstaged).includes("one.txt"),
  JSON.stringify({ staged: s.staged, unstaged: s.unstaged }));

s = await act("/git/unstage", { path: "three.txt" });
check("unstage of an added file leaves it untracked",
  !paths(s.staged).includes("three.txt") && paths(s.unstaged).includes("three.txt"),
  JSON.stringify({ staged: s.staged, unstaged: s.unstaged }));

writeFileSync(join(repo, "two.txt"), "changed\n");
s = await act("/git/refresh");
check("refresh picks up an outside edit", paths(s.unstaged).includes("two.txt"), JSON.stringify(s.unstaged));
s = await act("/git/discard", { path: "two.txt" });
check("discard reverts a tracked edit", readFileSync(join(repo, "two.txt"), "utf8") === "x\n" && !paths(s.unstaged).includes("two.txt"),
  readFileSync(join(repo, "two.txt"), "utf8"));

s = await act("/git/stageAll");
check("stage all leaves nothing unstaged", s.unstaged.length === 0, JSON.stringify(s.unstaged));

s = await act("/git/commit", { message: "third" });
check("commit", s.commits[0] === "third" && s.staged.length === 0, JSON.stringify({ commits: s.commits, staged: s.staged }));
const log = (await git("log", "--format=%s")).stdout.toString().trim().split("\n");
check("commit landed in the repository", log[0] === "third", log.join(","));

// --- teardown ------------------------------------------------------------

await driver("POST", "/git/close");
await until("sheet closed", async () => ((await state()).open ? undefined : true)).catch(() => {});
if (tab?.id) await driver("POST", "/tabs/close", { id: tab.id });

console.log(failures === 0 ? "\nall passed" : `\n${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
