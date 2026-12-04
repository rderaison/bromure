// First-run setup (SetupWindow.swift; macOS's MainView): the welcome, the
// browser image's download with its stages, or what went wrong.
"use strict";
window.BRAND_ACCENT = true;

const $ = (id) => document.getElementById(id);
const STAGES = [["download", "Download"], ["install", "Install"], ["personalize", "Personalize"], ["launch", "Launch"]];
let shown = null, stage = null, lastError = "";

function rail(failed) {
  const at = STAGES.findIndex(([id]) => id === stage);
  $("steps").replaceChildren(...STAGES.map(([, label], i) => {
    const state = at < 0 || i > at ? "upcoming" : i < at ? "done" : failed ? "failed" : "current";
    const mark = state === "done" ? icon(0xE73E) : state === "failed" ? "!" : null;
    return h("li." + state, h("span.dot", mark), label);
  }));
}

function head(eyebrow, title, subtitle, error) {
  $("eyebrow").textContent = eyebrow;
  $("eyebrow").classList.toggle("error", !!error);
  $("title").textContent = title;
  $("subtitle").textContent = subtitle;
}

function pane(name, content, footer) {
  shown = name;
  const c = $("content");
  c.replaceChildren(...content);
  c.style.animation = "none"; void c.offsetWidth; c.style.animation = "";  // again for each pane
  $("footer").replaceChildren(...footer.filter(Boolean));
  const main = $("footer").querySelector(".accent");
  if (main) main.focus();
}

function welcome() {
  stage = null;
  rail();
  head("Welcome", "Browse without leaving a trace",
    "Bromure Web opens every window in its own throwaway Linux VM. Close it, and everything it touched is gone.");
  const feature = (g, name, about) => h("div.feature", h("div.glyph", icon(g)),
    h("div", h("div.name", name), h("div.about", about)));
  pane("welcome", [
    feature(0xE81E, "Isolated by design", "Sites run in a separate VM, never on your PC."),
    feature(0xE72C, "Fresh every time", "Each session starts from a clean image — or keep a profile when you want one."),
    feature(0xE945, "Ready in a second", "Windows share the running browser when supported. New sessions start in a fresh VM."),
  ], [h("span", "One-time download, personalized for this PC."),
      h("button.btn.accent", { onclick: () => host.post({ type: "start" }) }, "Get Started")]);
}

function progress(m) {
  if (stage !== m.stage || shown !== "progress") { stage = m.stage; rail(); }
  if (shown !== "progress") {
    head("First-time setup", "Setting up Bromure Web",
      "Downloading the Linux and Chromium image and personalizing it for this PC. This only happens once.");
    pane("progress", [
      h("div", { id: "percent" }, h("span", { id: "num" }, "0"), h("small", "%")),
      h("div", { id: "bar", role: "progressbar", "aria-valuemin": "0", "aria-valuemax": "100" }, h("div", { id: "fill" })),
      h("div", { id: "status" }, h("span", { id: "text", "aria-live": "polite" }), h("span", { id: "left" })),
    ], [h("span.end", "A browser window opens as soon as it's ready.")]);
  }
  const busy = typeof m.fraction !== "number";
  $("bar").classList.toggle("busy", busy);
  $("percent").style.visibility = busy ? "hidden" : "";
  if (!busy) {
    const pct = Math.floor(Math.max(0, Math.min(1, m.fraction)) * 100);
    $("num").textContent = pct;
    $("fill").style.width = m.fraction * 100 + "%";
    $("bar").setAttribute("aria-valuenow", String(pct));
  } else {
    $("fill").style.width = "";
    $("bar").removeAttribute("aria-valuenow");
  }
  $("text").textContent = m.status;
  $("left").textContent = m.detail || "";
}

function failed(m) {
  stage = m.stage || "download";
  lastError = m.message;
  rail(true);
  head("Setup stopped", "Something went wrong", m.canSkip
    ? "Google Chrome and Cloudflare WARP couldn't be added. Try again, or continue without them: Chromium still works."
    : "The browser image couldn't be installed. Check your connection and try again.", true);
  pane("error", [h("div", { id: "error" }, m.message)], [
    h("button.btn", { onclick: (e) => { navigator.clipboard.writeText(lastError); e.target.textContent = "Copied"; } }, "Copy Details"),
    m.canSkip ? h("button.btn.end", { onclick: () => host.post({ type: "skip" }) }, "Continue without them") : null,
    h("button.btn.accent", { onclick: () => host.post({ type: "start" }) }, "Try Again"),
  ]);
}

$("min").addEventListener("click", () => host.post({ type: "minimize" }));
$("close").addEventListener("click", quit);
document.addEventListener("keydown", (e) => { if (e.key === "Escape" && !document.querySelector(".smoke")) quit(); });
let asking = false;
async function quit() {
  if (asking) return;
  if (shown === "progress") {
    asking = true;
    const stop = await dialog({
      title: "Stop the download?", body: "Bromure Web needs its browser image to open. The download starts over next time.",
      buttons: [{ label: "Keep downloading", accent: true, value: false }, { label: "Stop and quit", value: true }, ],
    });
    asking = false;
    if (stop !== true || dismissed) return;
  }
  host.post({ type: "quit" });
}
// Escape in the dialog resolves to its last button; here it keeps downloading.
let dismissed = false;
document.addEventListener("keydown", (e) => { dismissed = e.key === "Escape" && asking; }, true);
document.addEventListener("mousedown", () => { dismissed = false; }, true);
host.on("closeRequested", quit);
host.on("welcome", welcome);
host.on("progress", progress);
host.on("failed", failed);
