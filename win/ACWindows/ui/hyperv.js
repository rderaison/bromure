// Hyper-V can't be used (HyperVCheck.swift): why, in plain words, and what
// to do; the fix in one click where Windows allows it (as administrator:
// Windows asks first), and "Check again" once it's done.
"use strict";

const link = (what, text) => h("a", { onclick: () => host.post({ type: "open", what }) }, text);
const code = (text) => h("code", {}, text);

// Each case: the reason, its steps, and the buttons ({label, action}).
const CASES = {
  disabled: (m) => ({
    reason: "Hyper-V isn't turned on yet.",
    steps: [
      ["Select ", h("b", {}, "Turn on Hyper-V"), " below and approve Windows' prompt. It takes a minute or two."],
      ["Restart your PC when it asks."],
      ["Open Bromure Web again."],
    ],
    detail: ["Prefer doing it yourself? Open ", link("features", "Windows Features"),
             ", tick Hyper-V, select OK and restart. Or, in PowerShell as administrator: ", code(m.command)],
    primary: { label: "Turn on Hyper-V", action: "fix" },
    secondary: { label: "Windows Features", open: "features" },
  }),
  stopped: (m) => ({
    reason: "Hyper-V is turned on, but its service isn't running.",
    steps: [
      ["Select ", h("b", {}, "Start Hyper-V"), " below and approve Windows' prompt."],
      ["If it still won't start, restart your PC."],
    ],
    detail: ["In PowerShell as administrator: ", code(m.command)],
    primary: { label: "Start Hyper-V", action: "fix" },
  }),
  access: (m) => ({
    reason: "Your account isn't allowed to use Hyper-V yet.",
    steps: [
      ["Select ", h("b", {}, "Allow my account"), " below and approve Windows' prompt. It adds ", code(m.account),
       " to the Hyper-V Administrators group."],
      ["Sign out of Windows and back in (the change applies at sign-in)."],
      ["Open Bromure Web again."],
    ],
    detail: ["In PowerShell as administrator: ", code(m.command)],
    primary: { label: "Allow my account", action: "fix" },
  }),
  firmware: () => ({
    reason: "Virtualization is turned off in this PC's firmware.",
    steps: [
      ["Open ", link("recovery", "Recovery options"), ", select ", h("b", {}, "Restart now"), " under Advanced startup, then ",
       h("b", {}, "Troubleshoot › Advanced options › UEFI Firmware Settings"), "."],
      ["In the firmware settings, turn on Intel VT-x (Intel Virtualization Technology) or AMD-V (SVM Mode), then save and exit."],
      ["Back in Windows, open Bromure Web again. If Hyper-V isn't turned on yet, Bromure Web will help with that next."],
    ],
    detail: ["The setting's name and place depend on your PC's maker; its manual or support site has them."],
    secondary: { label: "Recovery options", open: "recovery" },
  }),
  home: () => ({
    reason: "Hyper-V isn't part of Windows Home.",
    steps: [
      ["Bromure Web needs Windows 11 Pro, Education or Enterprise, which include Hyper-V."],
      ["To upgrade, open ", link("activation", "Activation"), " in Settings and choose ", h("b", {}, "Upgrade your edition of Windows"), "."],
    ],
    detail: ["", link("learn", "About Hyper-V on Windows"), ""],
    secondary: { label: "Activation", open: "activation" },
  }),
  other: (m) => ({
    reason: "Hyper-V is there, but it didn't answer Bromure Web.",
    steps: [
      ["Restart your PC, then open Bromure Web again."],
      ["If it keeps happening, check that Hyper-V is turned on in ", link("features", "Windows Features"), "."],
    ],
    detail: ["Windows said: ", code(m.detail || "no details")],
    secondary: { label: "Windows Features", open: "features" },
  }),
};

const $ = (id) => document.getElementById(id);
let current = null;

function render(m) {
  current = (CASES[m.problem] || CASES.other)(m);
  $("reason").textContent = current.reason;
  $("steps").replaceChildren(...current.steps.map((parts) => h("li", {}, ...parts)));
  const d = $("detail");
  d.hidden = !current.detail;
  if (current.detail) d.replaceChildren(...current.detail);
  for (const [id, spec] of [["primary", current.primary], ["secondary", current.secondary]]) {
    const b = $(id);
    b.hidden = !spec;
    if (spec) b.textContent = spec.label;
  }
  fit();
}

function act(spec) {
  if (!spec) return;
  if (spec.action === "fix") {
    host.post({ type: "fix" });
    note("When it's done, select Check again (or restart first if Windows asks).", false);
  } else if (spec.open) {
    host.post({ type: "open", what: spec.open });
  }
}

function note(text, warn) {
  const n = $("note");
  n.textContent = text;
  n.hidden = !text;
  n.classList.toggle("warn", !!warn);
  fit();
}

// The window fits its content (as the picker).
function fit() {
  requestAnimationFrame(() => host.post({ type: "resize", height: Math.ceil($("body").getBoundingClientRect().bottom) }));
}

$("primary").addEventListener("click", () => act(current && current.primary));
$("secondary").addEventListener("click", () => act(current && current.secondary));
$("check").addEventListener("click", () => host.post({ type: "check" }));
$("close").addEventListener("click", () => host.post({ type: "quit" }));
document.addEventListener("keydown", (e) => { if (e.key === "Escape") host.post({ type: "quit" }); });
host.on("closeRequested", () => host.post({ type: "quit" }));
host.on("init", render);
host.on("stillBlocked", () => note("Hyper-V still can't be used. If you just changed something, Windows may need a restart first.", true));
