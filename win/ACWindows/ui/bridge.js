// What every page of the app's own windows shares: the messages to and from
// the program (WebWindow.swift), Windows' theme and accent, an element
// builder, and Fluent's controls that HTML doesn't have (ComboBox flyout,
// ContentDialog).
"use strict";

const host = {
  handlers: {},
  pending: {},
  seq: 0,
  post(msg) { window.chrome.webview.postMessage(msg); },
  on(type, fn) { this.handlers[type] = fn; },
  // A request the program answers ({type: "reply", id, ...}).
  ask(msg) {
    const id = ++this.seq;
    return new Promise((resolve) => {
      this.pending[id] = resolve;
      this.post({ ...msg, id });
    });
  },
};
window.chrome.webview.addEventListener("message", (e) => {
  const m = e.data;
  if (m.type === "reply" && host.pending[m.id]) {
    const r = host.pending[m.id];
    delete host.pending[m.id];
    r(m);
    return;
  }
  if (m.type === "theme") return applyTheme(m.dark, m.accent);
  const fn = host.handlers[m.type];
  if (fn) fn(m);
});

// --- Theme: Windows' dark mode and accent (its light/dark variants) ----------
function mix(hex, other, t) {
  const a = parseInt(hex.slice(1), 16), b = parseInt(other.slice(1), 16);
  const c = (s) => Math.round(((a >> s) & 255) * (1 - t) + ((b >> s) & 255) * t);
  return "#" + ((c(16) << 16) | (c(8) << 8) | c(0)).toString(16).padStart(6, "0");
}
function applyTheme(dark, accent) {
  const root = document.documentElement;
  root.classList.toggle("dark", !!dark);
  // Bromure's own blue (the launch picker) rather than Windows' accent.
  if (!accent || window.BRAND_ACCENT) return;
  const s = root.style;
  if (dark) {
    // Windows uses the accent's "light 2" in dark mode.
    const a = mix(accent, "#ffffff", 0.45);
    s.setProperty("--accent", a);
    s.setProperty("--accent-hover", mix(a, "#000000", 0.1));
    s.setProperty("--accent-pressed", mix(a, "#000000", 0.2));
    s.setProperty("--accent-text", mix(accent, "#ffffff", 0.6));
  } else {
    // ...and its "dark 1" in light mode.
    const a = mix(accent, "#000000", 0.12);
    s.setProperty("--accent", a);
    s.setProperty("--accent-hover", mix(a, "#ffffff", 0.1));
    s.setProperty("--accent-pressed", mix(a, "#ffffff", 0.2));
    s.setProperty("--accent-text", mix(accent, "#000000", 0.35));
  }
}

// --- Elements -------------------------------------------------------------------
// h("div.card.disabled", {onclick}, child, [children], "text")
function h(spec, props, ...children) {
  const [tag, ...classes] = spec.split(".");
  const el = document.createElement(tag || "div");
  if (classes.length) el.className = classes.join(" ");
  if (props && (typeof props !== "object" || props instanceof Node || Array.isArray(props))) {
    children.unshift(props);
    props = null;
  }
  for (const [k, v] of Object.entries(props || {})) {
    if (v === undefined || v === null || v === false) continue;
    if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (k === "style" && typeof v === "object") Object.assign(el.style, v);
    else if (k === "html") el.innerHTML = v;
    else if (k in el && typeof v !== "string") el[k] = v;
    else el.setAttribute(k, v === true ? "" : v);
  }
  const add = (c) => {
    if (c === null || c === undefined || c === false) return;
    if (Array.isArray(c)) return c.forEach(add);
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  };
  children.forEach(add);
  return el;
}
const icon = (glyph, cls = "") => h("span.icon" + (cls ? "." + cls : ""), String.fromCodePoint(glyph));

// --- ComboBox ---------------------------------------------------------------
// options: [{value, label, dot?, sep?}]; onchange(value).
let openFlyout = null;
function closeFlyout() {
  if (openFlyout) { openFlyout.remove(); openFlyout = null; }
}
document.addEventListener("mousedown", (e) => { if (openFlyout && !openFlyout.contains(e.target)) closeFlyout(); }, true);
window.addEventListener("blur", closeFlyout);
window.addEventListener("resize", closeFlyout);
function combo(options, value, onchange, { width, disabled } = {}) {
  const cur = options.find((o) => !o.sep && o.value === value) || options.find((o) => !o.sep);
  const label = (o) => [o && o.dot !== undefined ? h("span.dot" + (o.dot ? "" : ".none"), { style: o.dot ? { background: o.dot } : null }) : null,
    h("span", o ? o.label : "")];
  const btn = h("button.combo", { disabled, style: width ? { width: width + "px" } : null }, label(cur));
  const open = () => {
    closeFlyout();
    const r = btn.getBoundingClientRect();
    const list = h("div.flyout", { role: "listbox" });
    let sel = null;
    for (const o of options) {
      if (o.sep) { list.append(h("div.sep")); continue; }
      const item = h("div.item" + (o.value === value ? ".selected" : ""), { tabindex: -1, onclick: () => { closeFlyout(); onchange(o.value); btn.focus(); } }, label(o));
      if (o.value === value) sel = item;
      list.append(item);
    }
    list.style.minWidth = r.width + "px";
    document.body.append(list);
    // Centred on the selected item, as WinUI's ComboBox opens; kept on screen.
    const lh = list.getBoundingClientRect().height;
    let top = sel ? r.top - sel.offsetTop + 4 : r.bottom + 2;
    top = Math.max(8, Math.min(top, window.innerHeight - lh - 8));
    list.style.left = Math.min(r.left, window.innerWidth - list.getBoundingClientRect().width - 8) + "px";
    list.style.top = top + "px";
    openFlyout = list;
    if (sel) sel.scrollIntoView({ block: "nearest" });
  };
  btn.addEventListener("click", open);
  btn.addEventListener("keydown", (e) => {
    const vals = options.filter((o) => !o.sep);
    const i = vals.findIndex((o) => o.value === value);
    if (e.key === "ArrowDown" && i < vals.length - 1) { e.preventDefault(); onchange(vals[i + 1].value); }
    if (e.key === "ArrowUp" && i > 0) { e.preventDefault(); onchange(vals[i - 1].value); }
    if (e.key === "Enter" || e.key === " " || (e.key === "ArrowDown" && e.altKey)) { e.preventDefault(); open(); }
  });
  return btn;
}

// --- ContentDialog ----------------------------------------------------------
// buttons: [{label, accent?, danger?, value}]; resolves to the value (Escape:
// the last button's, Cancel by convention).
function dialog({ title, body, buttons, wide }) {
  return new Promise((resolve) => {
    const smoke = h("div.smoke");
    const done = (v) => { smoke.remove(); document.removeEventListener("keydown", key, true); resolve(v); };
    const footer = h("div.dialog-footer", buttons.map((b) =>
      h("button.btn" + (b.accent ? ".accent" : "") + (b.danger ? ".danger" : ""), { onclick: () => done(b.value) }, b.label)));
    const content = typeof body === "string" ? h("div", body) : body;
    smoke.append(h("div.dialog" + (wide ? ".wide" : ""), { role: "dialog" },
      h("div.dialog-body", h("div.subtitle", title), content), footer));
    const key = (e) => {
      if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); done(buttons[buttons.length - 1].value); }
      if (e.key === "Enter" && e.target.tagName !== "TEXTAREA") {
        const def = buttons.find((b) => b.accent);
        if (def) { e.preventDefault(); e.stopPropagation(); done(def.value); }
      }
    };
    document.addEventListener("keydown", key, true);
    document.body.append(smoke);
    const first = footer.querySelector(".accent") || footer.querySelector("button");
    first.focus();
  });
}

// Profile colours (macOS's ProfileColor), as Edge's avatar colours.
const PROFILE_COLORS = [
  ["blue", "Blue", "#0F6CBD"], ["red", "Red", "#C42B1C"], ["green", "Green", "#107C10"],
  ["orange", "Orange", "#CA5010"], ["purple", "Purple", "#8764B8"], ["pink", "Pink", "#E3008C"],
  ["teal", "Teal", "#038387"], ["gray", "Gray", "#69797E"],
];
const colorHex = (c) => (PROFILE_COLORS.find((x) => x[0] === c) || [])[2];

// The page is ready: the program sends what it was holding.
window.addEventListener("DOMContentLoaded", () => host.post({ type: "loaded" }));
