#!/usr/bin/env bun
// The approval banner's cards, operated like a person would: clicks and
// key presses delivered through the dev window (/input/mouse,
// /input/type), controls found by name (/ui/frames). Covers what the
// remote-e2e "banner path" can't, since /remote/resolve skips the card:
// picking options, typing an own answer (the text field must keep the
// keyboard while the workspace re-renders, and give it back to the
// terminal afterwards), Submit staying disabled until every question is
// answered, plan approval, tool denial.
//
// Needs the dev instance (scripts/pigeonctl launch); doesn't need it in
// front. Opens its own tab and closes it; restores the Remote Control
// switch.
const DRIVER = "http://127.0.0.1:8790";

let failures = 0;
const check = (name: string, ok: boolean, detail = "") => {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${!ok && detail ? `\n     ${detail}` : ""}`);
  if (!ok) failures++;
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const driver = async (method: string, path: string, body?: unknown) => {
  const response = await fetch(DRIVER + path, {
    method, body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await response.text();
  try { return JSON.parse(text); } catch { return text; }
};
async function until<T>(what: string, probe: () => Promise<T | undefined>, ms = 5000): Promise<T> {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    const value = await probe();
    if (value !== undefined) return value;
    await sleep(100);
  }
  throw new Error(`timed out waiting for ${what}`);
}

const frame = (id: string) => until(`control ${id}`, async () => (await driver("GET", "/ui/frames"))[id]);
const click = async (id: string) => {
  const f = await frame(id);
  await driver("POST", "/input/mouse", { x: f.x + Math.min(f.w / 2, 12), y: f.y + f.h / 2 });
  await sleep(250);
};
const type = (text: string) => driver("POST", "/input/type", { text });
const responder = () => driver("GET", "/input/responder");
const pending = async () => (await driver("GET", "/remote/state")).pending as any[];

const remoteWasOn: boolean = (await driver("GET", "/remote/state")).enabled;
await driver("POST", "/remote/enable", { enabled: true });
const tabID: string = (await driver("POST", "/tabs/new")).id;
await sleep(1200);
const info = await driver("GET", "/agent/info");
const surface: string = (await driver("GET", "/state")).tabs.find((t: any) => t.id === tabID).surface;

/// A PermissionRequest from Claude Code, held until the card answers it;
/// resolves to the hook's output.
const hold = (tool_name: string, tool_input: unknown): Promise<string> =>
  fetch(`http://127.0.0.1:${info.port}/permission`, {
    method: "POST",
    headers: { Authorization: `Bearer ${info.token}`, "X-Pigeon-Surface": surface, "Content-Type": "application/json" },
    body: JSON.stringify({ hook_event_name: "PermissionRequest", pigeon_source: "claude-code", tool_name, tool_input }),
  }).then((r) => r.text());
const decisionOf = (output: string) => JSON.parse(output).hookSpecificOutput?.decision;

const q0 = "Which color?";
const q1 = "Which fruits?";
const questions = [
  { question: q0, header: "Color", multiSelect: false,
    options: [{ label: "Red", description: "warm" }, { label: "Blue", description: "cool" }] },
  { question: q1, header: "Fruit", multiSelect: true,
    options: [{ label: "Apple", description: "a" }, { label: "Banana", description: "b" }, { label: "Cherry", description: "c" }] },
];

try {
  // --- question: options, own words, Enter -----------------------------------
  let output = hold("AskUserQuestion", { questions });
  await frame("approval.q0.option1");
  check("terminal has the keyboard before the card is touched", (await responder()).isSurface === true);
  await click("approval.q0.option1"); // Blue
  await click("approval.q1.option0"); // Apple
  await click("approval.q1.field");
  check("clicking the Other field gives it the keyboard", (await responder()).isText === true,
    JSON.stringify(await responder()));
  await type("Ki");
  // A workspace re-render (the tab's title changes) must not pull the
  // keyboard back to the terminal mid-answer.
  await driver("POST", "/tabs/rename", { id: tabID, title: "approval-ui-e2e" });
  await sleep(400);
  check("the field keeps the keyboard through a re-render", (await responder()).isText === true,
    JSON.stringify(await responder()));
  await type("wi\n"); // Return submits
  let decision = decisionOf(await output);
  check("picked options + typed answer are sent", decision?.behavior === "allow"
    && Bun.deepEquals(decision?.updatedInput?.answers, { [q0]: "Blue", [q1]: "Apple, Kiwi" })
    && Bun.deepEquals(decision?.updatedInput?.questions, questions), JSON.stringify(decision));
  const back = await until("keyboard back on the terminal", async () =>
    (await responder()).isSurface ? true : undefined).catch(() => false);
  check("the terminal gets the keyboard back", back === true, JSON.stringify(await responder()));
  const screen: string = await driver("GET", `/text?id=${tabID}`);
  check("nothing typed into the card reached the terminal", !screen.includes("Ki") && !screen.includes("wi"));

  // --- Submit waits for every question ------------------------------------------
  output = hold("AskUserQuestion", { questions });
  await frame("approval.q0.option0");
  await click("approval.submit");
  check("Submit does nothing with no answers", (await pending()).length === 1);
  await click("approval.q0.option0"); // Red
  await click("approval.submit");
  check("…nor with one question unanswered", (await pending()).length === 1);
  await click("approval.q1.option2"); // Cherry
  await click("approval.q1.option0"); // Apple
  await click("approval.q1.option2"); // Cherry off again
  await click("approval.submit");
  decision = decisionOf(await output);
  check("Submit sends once every question is answered (multi-select toggles)",
    Bun.deepEquals(decision?.updatedInput?.answers, { [q0]: "Red", [q1]: "Apple" }), JSON.stringify(decision));
  check("an untouched field never takes the keyboard", (await responder()).isSurface === true);

  // --- Answer in Terminal ---------------------------------------------------------
  output = hold("AskUserQuestion", { questions });
  await click("approval.release");
  check("Answer in Terminal hands it back (empty output)", (await output) === "");

  // --- plan --------------------------------------------------------------------------
  const planInput = { plan: "# Plan\n\n1. Do the thing", planFilePath: "/tmp/approval-ui-e2e.md" };
  output = hold("ExitPlanMode", planInput);
  await click("approval.approvePlan");
  decision = decisionOf(await output);
  check("Approve Plan echoes the plan", decision?.behavior === "allow"
    && Bun.deepEquals(decision?.updatedInput, planInput), JSON.stringify(decision));
  output = hold("ExitPlanMode", planInput);
  await click("approval.keepPlanning");
  decision = decisionOf(await output);
  check("Keep Planning sends it back", decision?.behavior === "deny"
    && decision?.message?.includes("did not approve the plan"), JSON.stringify(decision));

  // --- tool --------------------------------------------------------------------------
  output = hold("Bash", { command: "rm -rf build" });
  await click("approval.deny");
  check("Deny denies a tool", decisionOf(await output)?.behavior === "deny");
} catch (error) {
  check("no errors", false, String(error));
} finally {
  for (const request of await pending()) {
    await driver("POST", "/remote/resolve", { id: request.id, decision: "release" });
  }
  await driver("POST", "/tabs/close", { id: tabID });
  await driver("POST", "/remote/enable", { enabled: remoteWasOn });
}

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
