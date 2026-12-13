#!/usr/bin/env bun
// End-to-end test for who owns each app shortcut while the terminal has
// focus, against a running dev instance (`scripts/pigeonctl launch`).
//
// AppKit offers a key equivalent to the key window's views before the
// main menu, and the kernel ships default bindings for several of
// Pigeon's shortcuts (⌘F start_search, ⌘G navigate_search, ⌘K
// clear_screen, ⌘, open_config): a binding taken by the kernel never
// reaches the menu. POST /input/shortcut replays AppKit's order with a
// synthesized event (no real keyboard, no need to be frontmost) and
// reports who handled it and which Pigeon notifications it posted.
//
//   bun scripts/shortcuts-e2e.ts
//
// Opens and closes overlays in a fresh tab and closes that tab at the
// end. ⌘N, ⌘W and ⌘Q are left out (new window, closing things).

const DRIVER = `http://127.0.0.1:${process.env.PIGEON_DRIVER_PORT ?? "8790"}`;

let failures = 0;
const check = (name: string, ok: boolean, detail = "") => {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${!ok && detail ? `\n     ${detail}` : ""}`);
  if (!ok) failures++;
};

const driver = async (method: string, path: string, body?: unknown) => {
  const response = await fetch(DRIVER + path, {
    method,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await response.text();
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

type Result = { handledBy: string; posted: string[] };
const press = (key: string, ...mods: string[]): Promise<Result> =>
  driver("POST", "/input/shortcut", { key, mods });

const tabIDs = async () => ((await driver("GET", "/state")).tabs as { id: string }[]).map((t) => t.id);

// Everything the test changes is put back at the end: tabs it opened
// (by id, across windows) and the sidebar.
const initialTabs = new Set(await tabIDs());
const initialSidebar = await driver("GET", "/sidebar");
await driver("POST", "/tabs/new");
await sleep(1000);

try {
  // Shortcuts the surface hands to the menu: what the menu shows is what
  // the key does.
  {
    const r = await press("f", "cmd");
    await sleep(500);
    const search = await driver("GET", "/search");
    check("⌘F goes to the menu and opens Pigeon's search", r.handledBy === "menu" && search.open === true,
      JSON.stringify({ r, search }));
    await driver("POST", "/search/close");
  }
  {
    const r = await press("g", "cmd");
    check("⌘G goes to the menu and opens the Git sheet",
      r.handledBy === "menu" && r.posted.includes("pigeonOpenGit"), JSON.stringify(r));
    await driver("POST", "/git/close");
  }
  {
    const r = await press("b", "cmd");
    await sleep(400);
    const sidebar = await driver("GET", "/sidebar");
    check("⌘B goes to the menu and toggles the sidebar",
      r.handledBy === "menu" && sidebar.collapsed !== initialSidebar.collapsed, JSON.stringify({ r, sidebar }));
  }

  // Shortcuts the surface opens itself (⌘` would otherwise be the
  // system's next-window): handled in the window, never by the kernel.
  // The palette and the history toggle (a second press closes them); the
  // file browser is a sheet, closed through the driver.
  for (const [key, note, what] of [
    ["k", "pigeonOpenPalette", "command palette"],
    ["l", "pigeonOpenMessageHistory", "message history"],
    ["j", "pigeonOpenFileBrowser", "file browser"],
  ] as const) {
    const r = await press(key, "cmd");
    check(`⌘${key.toUpperCase()} opens the ${what} from the terminal`,
      r.handledBy === "window" && r.posted.includes(note), JSON.stringify(r));
    await sleep(400);
    if (key === "j") await driver("POST", "/browser/close");
    else await press(key, "cmd");
    await sleep(400);
  }

  // Kernel bindings Pigeon serves through action callbacks: the kernel
  // takes the key and Pigeon acts on the action.
  {
    const before = (await tabIDs()).length;
    const r = await press("t", "cmd");
    await sleep(800);
    const after = (await tabIDs()).length;
    check("⌘T is the kernel's new_tab binding and opens a tab", r.handledBy === "window" && after === before + 1,
      JSON.stringify({ r, before, after }));
  }

  // ⇧⌘G is no longer the Git shortcut (2026-12-13: ⌘G only).
  {
    const r = await press("g", "cmd", "shift");
    check("⇧⌘G does not open the Git sheet", !r.posted.includes("pigeonOpenGit"), JSON.stringify(r));
  }
} finally {
  for (const id of await tabIDs()) if (!initialTabs.has(id)) await driver("POST", "/tabs/close", { id });
  await driver("POST", "/sidebar", { collapsed: initialSidebar.collapsed });
}

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
