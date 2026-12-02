// The launch picker (macOS's LaunchPickerView): pick the profile to boot —
// or make one — and see the network its session uses; Open boots it.
"use strict";
window.BRAND_ACCENT = true;

const P = { profiles: [], selected: null, network: null };
const VISIBLE_ROWS = 5, ROW = 38;

// --- The brand band: rings ripple out from the mark (macOS's BrandHeader) -----
(function rings() {
  const c = document.getElementById("rings");
  const markWidth = 44;
  const t0 = performance.now();
  const draw = (now) => {
    const w = c.clientWidth, hh = c.clientHeight, dpr = devicePixelRatio;
    if (c.width !== w * dpr) { c.width = w * dpr; c.height = hh * dpr; }
    const g = c.getContext("2d");
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.clearRect(0, 0, w, hh);
    const t = (now - t0) / 1000 + 1000;
    for (let i = 0; i < 4; i++) {
      // Each ring grows from behind the mark and fades as it nears the edges.
      const p = ((t / 3.6 + i / 4) % 1);
      const rw = markWidth * 1.67 + p * w * 1.05, rh = rw * 0.62;
      g.strokeStyle = `rgba(255,255,255,${0.32 * (1 - p)})`;
      g.lineWidth = 1.2;
      g.setLineDash(i % 2 === 0 ? [] : [3, 4]);
      g.beginPath();
      g.ellipse(w / 2, hh / 2, rw / 2, rh / 2, 0, 0, Math.PI * 2);
      g.stroke();
    }
    requestAnimationFrame(draw);
  };
  requestAnimationFrame(draw);
})();

// --- Profiles ---------------------------------------------------------------------
function renderList() {
  const list = document.getElementById("list");
  const rows = P.profiles.map((p) => {
    const sel = p.id === P.selected;
    const row = h("div.prow" + (sel ? ".selected" : ""), {
      role: "option", "aria-selected": sel ? "true" : "false", "data-id": p.id, title: p.comments || null,
      onclick: () => { P.selected = p.id; renderList(); list.focus(); },
      ondblclick: () => { P.selected = p.id; openSelected(); },
    },
      h("span.dot" + (p.color ? "" : ".none"), { style: p.color ? { background: colorHex(p.color) } : null }),
      h("span.pname", p.name),
      h("button.edit", { title: "Edit Profile…", "aria-label": "Edit Profile…",
        onclick: (e) => { e.stopPropagation(); host.post({ type: "edit", id: p.id }); } }, icon(0xE9E9)),
      h("span.icon.check", String.fromCodePoint(0xEC61)));
    return row;
  });
  rows.push(h("div.prow.new", { onclick: newProfile }, icon(0xE710), h("span", "New Profile…")));
  list.replaceChildren(...rows);
  const n = Math.min(P.profiles.length + 1, VISIBLE_ROWS);
  list.style.height = n * (ROW + 2) + 6 + "px";
  list.style.overflowY = P.profiles.length + 1 <= VISIBLE_ROWS ? "hidden" : "auto";
  const sel = list.querySelector(".selected");
  if (sel) sel.scrollIntoView({ block: "nearest" });
  host.post({ type: "resize", height: document.body.scrollHeight });
}

function renderNetwork() {
  const n = P.network || { title: "Shared (NAT)", detail: "Shares your PC’s connection" };
  document.getElementById("network").replaceChildren(
    h("div.nicon", icon(0xE774)),
    h("div", { style: { minWidth: 0 } }, h("div.ntitle", n.title), h("div.caption.secondary", n.detail)));
}

function move(delta) {
  const i = P.profiles.findIndex((p) => p.id === P.selected);
  if (i < 0) return;
  P.selected = P.profiles[Math.max(0, Math.min(P.profiles.length - 1, i + delta))].id;
  renderList();
}

function openSelected() { if (P.selected) host.post({ type: "open", id: P.selected }); }
function cancel() { host.post({ type: "cancel" }); }

// The new-profile form (macOS's NewProfileForm): a name and a colour.
async function newProfile() {
  let color = P.suggestedColor || null;
  const name = h("input.input", { placeholder: "Profile Name", style: { width: "100%" } });
  const swatches = h("div.swatches");
  const drawSwatches = () => swatches.replaceChildren(
    h("button.swatch.none" + (color ? "" : ".selected"), { title: "None", onclick: () => { color = null; drawSwatches(); } }, color ? "" : icon(0xE73E)),
    ...PROFILE_COLORS.map(([v, label, hex]) => h("button.swatch" + (color === v ? ".selected" : ""),
      { title: label, style: { background: hex }, onclick: () => { color = v; drawSwatches(); } }, color === v ? icon(0xE73E) : "")));
  drawSwatches();
  const body = h("div.newform", name, h("div", h("div.caption.secondary", { style: { marginBottom: "6px" } }, "Color"), swatches));
  setTimeout(() => name.focus(), 50);
  const ok = await dialog({ title: "New Profile", body,
    buttons: [{ label: "Create", accent: true, value: true }, { label: "Cancel", value: false }] });
  const n = name.value.trim();
  if (!ok || !n) { document.getElementById("list").focus(); return; }
  const r = await host.ask({ type: "create", name: n, color });
  if (r.profile) {
    P.profiles.push(r.profile);
    P.selected = r.profile.id;
    renderList();
    document.getElementById("list").focus();
  }
}

document.getElementById("open").addEventListener("click", openSelected);
document.getElementById("cancel").addEventListener("click", cancel);
document.getElementById("close").addEventListener("click", cancel);
document.addEventListener("keydown", (e) => {
  if (document.querySelector(".smoke")) return;
  if (e.key === "ArrowDown") { e.preventDefault(); move(1); }
  if (e.key === "ArrowUp") { e.preventDefault(); move(-1); }
  if (e.key === "Enter") { e.preventDefault(); openSelected(); }
  if (e.key === "Escape") { e.preventDefault(); cancel(); }
});
host.on("closeRequested", cancel);

host.on("init", (m) => {
  P.profiles = m.profiles;
  P.selected = m.selected || (m.profiles[0] && m.profiles[0].id);
  P.network = m.network;
  P.suggestedColor = m.suggestedColor;
  renderList();
  renderNetwork();
  document.getElementById("list").focus();
});
// A profile edited, made or deleted elsewhere: the current list, the
// selection kept when it still exists.
host.on("profiles", (m) => {
  P.profiles = m.profiles;
  if (!P.profiles.some((p) => p.id === P.selected)) P.selected = P.profiles[0] && P.profiles[0].id;
  renderList();
});
