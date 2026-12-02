// The session recording's viewer (macOS's TraceView): the requests as they
// come, a filter, each one's headers, data and response.
"use strict";

const T = { events: [], byId: new Map(), selected: null, filter: "", recording: true, session: "" };

function hostOf(e) { try { return e.hostname || new URL(e.url).host; } catch (_) { return ""; } }
function pathOf(e) { try { const u = new URL(e.url); return u.pathname + u.search; } catch (_) { return e.url; } }
function timeOf(e) {
  const d = new Date((e.timestamp || 0) > 1e12 ? e.timestamp : (e.timestamp || 0) * 1000);
  return d.toLocaleTimeString([], { hour12: false });
}
function matches(e) {
  if (!T.filter) return true;
  const f = T.filter.toLowerCase();
  return e.url.toLowerCase().includes(f) || (e.method || "").toLowerCase().includes(f) || String(e.statusCode || "").includes(f) ||
    (e.mimeType || "").toLowerCase().includes(f);
}

function renderBar() {
  const shown = T.events.filter(matches).length;
  document.getElementById("bar").replaceChildren(
    h("span.rec", h("span.live" + (T.recording ? ".on" : "")), T.recording ? "Recording" : "Paused"),
    h("button.btn", { onclick: () => host.post({ type: "record", on: !T.recording }) }, icon(T.recording ? 0xE769 : 0xE7C8), T.recording ? "Pause" : "Record"),
    h("input.input", { placeholder: "Filter (URL, method, status, type)", value: T.filter, style: { width: "320px" },
      oninput: (e) => { T.filter = e.target.value; renderRows(); renderBar(); } }),
    h("span.count", T.filter ? `${shown} of ${T.events.length} requests` : `${T.events.length} requests`),
    h("span.grow"),
    h("button.btn", { onclick: () => host.post({ type: "clear" }) }, icon(0xE74D), "Clear"),
    h("button.btn.accent", { onclick: () => host.post({ type: "export" }), disabled: !T.events.length }, icon(0xE74E), "Save…"));
  const f = document.querySelector("#bar input");
  if (f && document.activeElement !== f && T.filter) f.focus();
}

function row(e) {
  const err = e.errorText || (e.statusCode || 0) >= 400;
  return h("tr.row" + (T.selected === e.id ? ".sel" : "") + (err ? ".err" : ""), { "data-id": e.id, onclick: () => select(e.id) },
    h("td.t", timeOf(e)), h("td.m", e.method), h("td.s", e.errorText ? "failed" : e.statusCode == null ? "…" : String(e.statusCode)),
    h("td.h", hostOf(e)), h("td.p", { title: e.url }, pathOf(e)), h("td.k", e.mimeType || ""),
    h("td.d", e.duration != null ? Math.round(e.duration) + " ms" : ""));
}

function renderRows() {
  const rows = T.events.filter(matches).map(row);
  document.getElementById("rows").replaceChildren(...(rows.length ? rows : [h("tr", h("td.empty", { colSpan: 7 },
    T.recording ? "Requests appear here as the session makes them." : "Recording is paused."))]));
}

function kv(obj) {
  const keys = Object.keys(obj || {}).sort();
  if (!keys.length) return h("div.secondary", "None");
  return h("div.kv", ...keys.flatMap((k) => [h("div.k", k), h("div.v", String(obj[k]))]));
}
function pretty(text, mime) {
  if (!text) return null;
  if ((mime || "").includes("json")) { try { return JSON.stringify(JSON.parse(text), null, 2); } catch (_) {} }
  return text;
}

function select(id) {
  T.selected = id;
  const e = T.byId.get(id);
  const d = document.getElementById("detail");
  d.classList.toggle("open", !!e);
  document.querySelectorAll("tr.row").forEach((r) => r.classList.toggle("sel", r.dataset.id === id));
  if (!e) return;
  d.replaceChildren(
    h("div.subtitle", `${e.method} ${e.errorText ? "failed" : e.statusCode ?? "pending"}`),
    h("div.url", e.url),
    h("div.kv",
      h("div.k", "Type"), h("div.v", e.mimeType || "—"),
      h("div.k", "Duration"), h("div.v", e.duration != null ? Math.round(e.duration) + " ms" : "—"),
      h("div.k", "Initiator"), h("div.v", e.initiator || "—"),
      e.documentUrl ? [h("div.k", "Page"), h("div.v", e.documentUrl)] : null,
      e.redirectFrom ? [h("div.k", "Redirected from"), h("div.v", e.redirectFrom)] : null,
      e.errorText ? [h("div.k", "Error"), h("div.v", e.errorText)] : null),
    h("h3", "Request headers"), kv(e.requestHeaders),
    e.postData ? [h("h3", "Request data"), h("pre", pretty(e.postData, (e.requestHeaders || {})["Content-Type"]))] : null,
    e.formFields && e.formFields.length ? [h("h3", "Form fields"), h("div.kv", ...e.formFields.flatMap((f) => [h("div.k", `${f.name} (${f.type})`), h("div.v", f.value)]))] : null,
    h("h3", "Response headers"), kv(e.responseHeaders),
    e.responseBody ? [h("h3", "Response" + (e.responseBodyTruncated ? " (truncated)" : "")), h("pre", pretty(e.responseBody, e.mimeType))] : null);
}

let pending = false;
function later() {
  if (pending) return;
  pending = true;
  requestAnimationFrame(() => { pending = false; renderRows(); renderBar(); if (T.selected) select(T.selected); });
}

host.on("init", (m) => {
  T.events = m.events || [];
  T.byId = new Map(T.events.map((e) => [e.id, e]));
  T.recording = m.recording;
  T.session = m.session;
  T.selected = null;
  document.getElementById("detail").classList.remove("open");
  renderRows();
  renderBar();
});
host.on("event", (m) => {
  const e = m.event;
  if (T.byId.has(e.id)) {
    const i = T.events.findIndex((x) => x.id === e.id);
    if (i >= 0) T.events[i] = e;
  } else {
    T.events.push(e);
  }
  T.byId.set(e.id, e);
  later();
});
host.on("state", (m) => { T.recording = m.recording; renderBar(); renderRows(); });
host.on("closeRequested", () => host.post({ type: "close" }));
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") host.post({ type: "close" });
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    const list = T.events.filter(matches);
    const i = list.findIndex((x) => x.id === T.selected);
    const n = list[Math.max(0, Math.min(list.length - 1, i + (e.key === "ArrowDown" ? 1 : -1)))];
    if (n) { e.preventDefault(); select(n.id); document.querySelector(`tr[data-id="${CSS.escape(n.id)}"]`)?.scrollIntoView({ block: "nearest" }); }
  }
});
