// A profile's settings: macOS's ProfileSettingsView (its categories, their
// order, its texts and rules), as a Windows 11 Settings page. The program
// sends the profile ({type: "init"}) and saves what comes back.
"use strict";

const CATEGORIES = [
  ["general", "General", 0xE713, "#8e8e93"],
  ["performance", "Performance", 0xE945, "#ff9500"],
  ["media", "Media", 0xE767, "#ff2d55"],
  ["fileTransfer", "File Transfer", 0xE8AB, "#32ade6"],
  ["hostIsolation", "Host Isolation", 0xE7F8, "#30b0c7"],
  ["network", "Network Isolation", 0xE774, "#5856d6"],
  ["privacy", "Privacy & Safety", 0xE72E, "#007aff"],
  ["extensions", "Extensions", 0xEA86, "#00c7be"],
  ["vpnAds", "VPN & Ads", 0xEA18, "#34c759"],
  ["enterprise", "Enterprise", 0xE821, "#af52de"],
  ["advanced", "Advanced", 0xE90F, "#8e8e93"],
];

const LANGUAGES = [
  ["", "Same as Windows"], null, ["en_US", "English"], ["fr_FR", "Français"], ["de_DE", "Deutsch"],
  ["es_ES", "Español"], ["pt_BR", "Português"], ["ja_JP", "日本語"],
  ["zh_TW", "中文（繁體）"], ["zh_CN", "中文（简体）"],
];
const CURATED = [
  { name: "uBlock Origin Lite", extensionID: "ddkjiahejlhfcafbddmgiahcphecmpfh" },
  { name: "Privacy Badger", extensionID: "pkehgijcmpdhfbdbbnkijodmdjhbjlgp" },
];
const CITIES = [
  ["New York", "America/New_York"], ["Los Angeles", "America/Los_Angeles"], ["Chicago", "America/Chicago"],
  ["London", "Europe/London"], ["Paris", "Europe/Paris"], ["Berlin", "Europe/Berlin"], ["Tokyo", "Asia/Tokyo"],
  ["Shanghai", "Asia/Shanghai"], ["Dubai", "Asia/Dubai"], ["Sydney", "Australia/Sydney"], ["Mumbai", "Asia/Kolkata"],
  ["São Paulo", "America/Sao_Paulo"], ["Toronto", "America/Toronto"], ["Singapore", "Asia/Singapore"],
  ["Hong Kong", "Asia/Hong_Kong"], ["Seoul", "Asia/Seoul"], ["Moscow", "Europe/Moscow"], ["Istanbul", "Europe/Istanbul"],
  ["Mexico City", "America/Mexico_City"], ["Johannesburg", "Africa/Johannesburg"],
];
const QUALITIES = [["low", "Low (640×480)"], ["medium", "Medium (1280×720)"], ["high", "High (1920×1080)"]];
const CONNECT_ON_STARTUP = "Automatically connect the VPN when the browser session starts. You can always toggle it from the window’s VPN button.";

const S = {
  p: null,        // the draft profile (macOS's Profile, as JSON)
  sec: {},        // secrets the profile JSON doesn't hold (the DPAPI store's)
  env: {},        // facts about this PC and the profile
  cat: "general",
  ui: {},         // view state: extension URL field, VT status...
};
const st = () => S.p.settings;

// --- Rendering -------------------------------------------------------------------
function render() {
  // Keep focus (and the caret) in the field being typed in across a re-render.
  const a = document.activeElement;
  const key = a && a.dataset ? a.dataset.k : null;
  const sel = key && a.selectionStart !== undefined ? [a.selectionStart, a.selectionEnd] : null;
  const scroll = document.getElementById("main").scrollTop;
  renderNav();
  const content = document.getElementById("content");
  const page = PAGES[S.cat]();
  content.replaceChildren(...page);
  renderFooter();
  document.getElementById("main").scrollTop = scroll;
  if (key) {
    const el = content.querySelector(`[data-k="${CSS.escape(key)}"]`);
    if (el) {
      el.focus();
      if (sel && el.setSelectionRange) try { el.setSelectionRange(sel[0], sel[1]); } catch (_) {}
    }
  }
}

function renderNav() {
  const p = S.p;
  const who = document.getElementById("who");
  const initial = (p.name.trim()[0] || "?").toUpperCase();
  who.replaceChildren(
    h("div.avatar", { style: { background: colorHex(p.color) || "#69797E" } }, initial),
    h("div", { style: { minWidth: 0 } }, h("div.name", p.name || "Untitled"), h("div.caption.secondary", "Profile settings")));
  const list = document.getElementById("nav-list");
  list.replaceChildren(...CATEGORIES.map(([id, label, glyph, color]) =>
    h("div.nav-item" + (S.cat === id ? ".selected" : ""), {
      role: "tab", tabindex: 0, "aria-selected": S.cat === id ? "true" : "false",
      onclick: () => select(id),
      onkeydown: (e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); select(id); } },
    }, h("span.tile", { style: { background: `linear-gradient(${color}, ${mix(color, "#000000", 0.12)})` } }, icon(glyph)), label)));
}

function select(id) {
  if (S.cat === id) return;
  S.cat = id;
  document.getElementById("main").scrollTop = 0;
  const c = document.getElementById("content");
  c.style.animation = "none";
  void c.offsetWidth;
  c.style.animation = "";
  render();
}

function renderFooter() {
  const f = document.getElementById("footer");
  const ro = S.env.readOnly;
  f.replaceChildren(
    h("span.note.caption", "Changes apply to this profile’s next windows."),
    ro ? null : h("button.btn.accent", { onclick: save }, "Save"),
    h("button.btn", { onclick: cancel }, ro ? "Close" : "Cancel"));
}

// --- Bindings ----------------------------------------------------------------
function getPath(path) {
  if (path.startsWith("$")) return S.sec[path.slice(1)];
  return path.split(".").reduce((o, k) => (o == null ? undefined : o[k]), S.p);
}
function setPath(path, v) {
  if (path.startsWith("$")) { S.sec[path.slice(1)] = v; return; }
  const ks = path.split(".");
  let o = S.p;
  for (const k of ks.slice(0, -1)) { if (o[k] == null) o[k] = {}; o = o[k]; }
  o[ks[ks.length - 1]] = v;
}
// A change: its rule (macOS's onChange), then the page again.
function change(path, v) {
  const before = getPath(path);
  setPath(path, v);
  const rule = RULES[path];
  if (rule) rule(v, before);
  render();
}

// --- Controls ------------------------------------------------------------------------
function toggle(path, { disabled, onset } = {}) {
  const on = !!getPath(path);
  const el = h("div.toggle" + (on ? ".on" : "") + (disabled ? ".disabled" : ""), {
    role: "switch", tabindex: disabled ? -1 : 0, "aria-checked": on ? "true" : "false", "data-k": path,
    onclick: () => (onset ? onset(!on) : change(path, !on)),
    onkeydown: (e) => { if (e.key === " " || e.key === "Enter") { e.preventDefault(); el.click(); } },
  }, h("span.state", on ? "On" : "Off"), h("span.switch"));
  return el;
}
function textField(path, { placeholder, password, mono, width, multiline, rows, number, disabled, onblur } = {}) {
  const v = getPath(path);
  const props = {
    "data-k": path, placeholder: placeholder || "", disabled, spellcheck: false,
    style: { width: width ? width + "px" : multiline ? "100%" : null },
    oninput: (e) => {
      let val = e.target.value;
      if (number) { val = val.replace(/[^0-9]/g, ""); e.target.value = val; val = val === "" ? 0 : Math.min(65535, parseInt(val, 10)); }
      const before = getPath(path);
      setPath(path, val);
      if (RULES[path] || DEPENDS.has(path) || (before === "" || before === 0) !== (val === "" || val === 0)) change(path, val);
      else renderNav();
    },
    onblur,
  };
  const cls = (multiline ? "textarea.input" : "input.input") + (mono ? ".mono" : "");
  const el = h(cls, props);
  if (multiline) { el.rows = rows || 6; el.value = v || ""; } else {
    el.type = password ? "password" : "text";
    el.value = number ? (v ? String(v) : "") : (v == null ? "" : v);
  }
  return el;
}
function comboFor(path, options, { width, disabled, map } = {}) {
  const v = getPath(path);
  const opts = options.map((o) => (o === null ? { sep: true } : { value: o[0], label: o[1], dot: o[2] }));
  return combo(opts, map ? map.get(v) : v, (nv) => change(path, map ? map.set(nv) : nv), { width, disabled });
}
// A Windows Settings card: icon, title (and badge), description, control.
function card(title, desc, control, { glyph, badge, disabled, column } = {}) {
  return h("div.card" + (disabled ? ".disabled" : "") + (column ? ".column" : ""),
    column ? null : (glyph ? icon(glyph, "card-icon") : null),
    h("div.card-text",
      h("div", title, badge ? h("span.badge", badge) : null),
      desc ? h("div.card-desc", desc) : null),
    control ? h("div.card-control", control) : null);
}
function toggleCard(title, desc, path, opts = {}) {
  return card(title, desc, toggle(path, opts), opts);
}
// A card with settings under it (an expanded Settings Expander).
function group(head, ...subs) {
  return h("div.group", head, ...subs.flat().filter(Boolean).map((s) => (s.classList && s.classList.contains("sub") ? s : h("div.sub", s))));
}
function sub(...children) { return h("div.sub", ...children); }
function subRow(...children) { return h("div.sub.row", ...children); }
function infobar(kind, text, glyph) {
  const g = glyph || { info: 0xE946, warning: 0xE7BA, error: 0xEA39, success: 0xE73E }[kind];
  return h("div.infobar." + kind, icon(g), h("div", text));
}
function pageHeader(title, subtitle) {
  return [h("div.title", title), h("div.page-sub", subtitle)];
}
function sectionLabel(text) { return h("div.section-label", text); }
async function pick(kind) {
  const r = await host.ask({ type: "pick", kind });
  if (r.error) await dialog({ title: r.errorTitle || "Couldn’t open the file", body: r.error, buttons: [{ label: "OK", accent: true }] });
  return r.cancelled || r.error ? null : r;
}

// --- Rules (macOS's onChange handlers) --------------------------------------------
const DEPENDS = new Set(["settings.proxyHost", "settings.ikev2ProxyHost", "settings.virusTotalAPIKey", "name"]);
const RULES = {
  "settings.persistent": (v) => { if (!v) { st().encryptOnDisk = false; st().phishingWarning = false; } },
  "settings.enableGPU": (v) => { if (!v) st().enableWebGL = false; },
  "settings.browser": (v) => {
    if (v === "chromium" && st().chromeEnrollmentToken) enrollmentAlert();
  },
  "settings.chromeEnrollmentToken": (v, before) => {
    if (!before && v && st().browser === "chromium") enrollmentAlert();
  },
  "settings.virusTotalAPIKey": () => { S.ui.vt = null; },
  "settings.proxyHost": () => { S.ui.proxyError = null; },
};

async function enrollmentAlert() {
  const disk = S.env.profileDiskExists;
  const v = await dialog({
    title: "Managed browsing requires Google Chrome",
    body: disk
      ? "Google Workspace can only manage the Google Chrome browser, and this profile’s saved browsing data was created by Chromium. Delete the profile data in General settings first, then switch the browser to Google Chrome."
      : "Google Workspace can only manage the Google Chrome browser. Switch this profile to Google Chrome to use the enrollment token.",
    buttons: disk ? [{ label: "OK", accent: true, value: "ok" }]
      : [{ label: "Switch to Google Chrome", accent: true, value: "switch" }, { label: "Cancel", value: "cancel" }],
  });
  if (v === "switch") st().browser = "chrome";
  else st().chromeEnrollmentToken = "";
  render();
}

// --- General ----------------------------------------------------------------------
function general() {
  const s = st(), disk = S.env.profileDiskExists;
  const colors = [["", "None", ""], null, ...PROFILE_COLORS.map(([v, l, c]) => [v, l, c])];
  return [
    ...pageHeader("General", "Basic profile settings"),
    card("Profile Name", null, textField("name", { placeholder: "Name", width: 280 }), { glyph: 0xE77B }),
    card("Default Profile", "Preselect this profile in the profile chooser shown before each new browser session — instead of the one you used last.",
      toggle("$isDefault", { onset: (v) => { S.sec.isDefault = v; host.post({ type: "setDefault", on: v }); render(); } }), { glyph: 0xE734 }),
    group(
      card("Browser", disk ? `This profile's saved browsing data was created by ${s.browser === "chrome" ? "Google Chrome" : "Chromium"}. Delete the profile data below to switch browsers.` : null,
        comboFor("settings.browser", [["chromium", "Chromium", "#3b70de"], ["chrome", "Google Chrome", "#db3326"]], { width: 220, disabled: disk }), { glyph: 0xE774 })),
    group(
      card("Retain Browsing Data", "Keep your bookmarks, history, cookies, and passwords between sessions. When turned off, everything is erased each time you close the browser.",
        toggle("settings.persistent"), { glyph: 0xE74E }),
      s.persistent && disk ? subRow(
        h("div.secondary", S.env.hasActiveSession ? "Close the session before deleting browsing data." : "Permanently delete all saved browsing data for this profile."),
        h("button.btn.danger", { disabled: S.env.hasActiveSession, onclick: deleteDataClicked }, icon(0xE74D), "Delete Browsing Data…")) : null),
    card("Window Color", "A colored border around the browser window helps you tell profiles apart at a glance.",
      comboFor("color", colors, { width: 200, map: { get: (v) => v || "", set: (v) => v || null } }), { glyph: 0xE790 }),
    card("Home Page", "The website that opens when you launch this profile.",
      textField("settings.homePage", { placeholder: "https://", width: 320 }), { glyph: 0xE80F }),
    card("Language", "The language used by the browser. “Same as Windows” follows your PC’s language. Choosing a specific language reduces browser fingerprinting.",
      comboFor("settings.locale", LANGUAGES, { width: 220, map: { get: (v) => v || "", set: (v) => v || null } }), { glyph: 0xF2B7 }),
    card("Comments", "A short note about this profile. Shown when you hover over it in the profile list.",
      null, { column: true }),
    textField("comments", { multiline: true, rows: 3 }),
  ].map((el, i, a) => (el && el.tagName === "TEXTAREA" ? attachUnder(a[i - 1], el) : el)).filter(Boolean);
}
// A textarea inside the card above it (the card is "column").
function attachUnder(cardEl, el) { cardEl.append(el); return null; }

async function deleteDataClicked() {
  const v = await dialog({
    title: "Delete browsing data?",
    body: "This will permanently delete all bookmarks, history, cookies, and passwords for this profile. This cannot be undone.",
    buttons: [{ label: "Delete All Data", accent: true, danger: true, value: true }, { label: "Cancel", value: false }],
  });
  if (!v) return;
  const r = await host.ask({ type: "deleteData" });
  if (r.ok) { S.env.profileDiskExists = false; render(); }
}

// --- Performance --------------------------------------------------------------------
function performance_() {
  const gpu = st().enableGPU;
  return [
    ...pageHeader("Performance", "Control how the browser uses your PC’s hardware"),
    toggleCard("GPU Acceleration", "Uses your PC’s graphics card to make web pages render faster. Turn this off if you notice visual glitches or display problems.", "settings.enableGPU"),
    // macOS's Metal Renderer; on Windows the GPU path is VirGL (the same profile setting).
    toggleCard("VirGL Renderer", "Draws pages with your PC’s graphics card through VirGL (OpenGL), and lets it decode H.264 video. Applies to new windows. Turn this off if pages draw incorrectly.", "settings.enableMetalRenderer", { disabled: !gpu }),
    toggleCard("WebGL", "Lets websites display 3D graphics and interactive content. Required by some games, maps, and data visualizations.", "settings.enableWebGL", { disabled: !gpu }),
    toggleCard("Hardware Video Decoding", "Decodes video with your PC’s graphics card, which uses less CPU. Turn this off if videos go black or stop playing.", "settings.hardwareVideoDecode", { disabled: !gpu || !st().enableMetalRenderer }),
    toggleCard("Zero-Copy Rasterization", "Reduces memory copies during page rendering. Improves performance on most systems.", "settings.enableZeroCopy"),
    toggleCard("Smooth Scrolling", "Animates mouse-wheel scrolling for a smoother feel. Touchpad scrolling always follows your fingers exactly.", "settings.enableSmoothScrolling"),
    toggleCard("Strict Site Isolation", "Runs every website in its own process, which protects sites from each other but costs a lot of memory on ad-heavy pages (dozens of processes for one tab). Off keeps a separate process only for sites you sign in to.", "settings.strictSiteIsolation"),
  ];
}

// --- Media ----------------------------------------------------------------------------
let previewStream = null, meterTimer = null;
// The chosen device's stream (matched by its name: the page's ids aren't
// Windows'), else the default one.
async function streamFor(kind, name, constraints) {
  const first = await navigator.mediaDevices.getUserMedia({ [kind]: constraints });
  if (!name) return first;
  const want = (await navigator.mediaDevices.enumerateDevices())
    .find((d) => d.kind === (kind === "video" ? "videoinput" : "audioinput") && d.label === name);
  const current = first.getTracks()[0] && first.getTracks()[0].getSettings().deviceId;
  if (!want || want.deviceId === current) return first;
  first.getTracks().forEach((t) => t.stop());
  return navigator.mediaDevices.getUserMedia({ [kind]: { ...(constraints === true ? {} : constraints), deviceId: { exact: want.deviceId } } });
}
function stopPreviews() {
  if (previewStream) { previewStream.getTracks().forEach((t) => t.stop()); previewStream = null; }
  if (meterTimer) { cancelAnimationFrame(meterTimer); meterTimer = null; }
}
function cameraPreview(effects) {
  const box = h("div.preview", h("div.none", icon(0xE714), h("span", "Starting the camera…")));
  const video = h("video", { autoplay: true, muted: true, playsInline: true });
  streamFor("video", S.ui.cameraName, { width: 1280, height: 720 }).then((stream) => {
    previewStream = stream;
    video.srcObject = stream;
    box.replaceChildren(video);
    if (effects) box.append(overlayCanvas(video));
  }).catch(() => box.replaceChildren(h("div.none", icon(0xE714), h("span", "No camera"))));
  return box;
}
function micMeter() {
  const bar = h("div");
  const m = h("div.meter", bar);
  streamFor("audio", S.ui.micName, true).then((stream) => {
    previewStream = stream;
    const ctx = new AudioContext();
    const an = ctx.createAnalyser();
    an.fftSize = 512;
    ctx.createMediaStreamSource(stream).connect(an);
    const data = new Uint8Array(an.fftSize);
    const tick = () => {
      an.getByteTimeDomainData(data);
      let peak = 0;
      for (const x of data) peak = Math.max(peak, Math.abs(x - 128));
      bar.style.width = Math.min(100, (peak / 128) * 180) + "%";
      meterTimer = requestAnimationFrame(tick);
    };
    tick();
  }).catch(() => m.replaceWith(h("span.secondary", "No microphone")));
  return m;
}
function media() {
  const s = st();
  stopPreviews();
  const vol = h("input", {
    type: "range", min: 0, max: 100, step: 5, value: s.audioVolume, "data-k": "settings.audioVolume",
    style: { "--fill": s.audioVolume + "%" },
    oninput: (e) => { s.audioVolume = parseInt(e.target.value, 10); e.target.style.setProperty("--fill", s.audioVolume + "%"); volLabel.textContent = s.audioVolume + "%"; },
  });
  const volLabel = h("span", { style: { width: "40px", textAlign: "right" } }, s.audioVolume + "%");
  const hasEffects = !!(s.webcamEffects && (s.webcamEffects.cityName || s.webcamEffects.displayName || s.webcamEffects.logoPNGData || s.webcamEffects.faceSwapEnabled));
  // macOS's device pickers: Windows' devices ("Default": Windows' choice).
  const devs = S.env.devices || {};
  const picker = (path, list) => comboFor(path, [["", "Default"], null, ...(list || []).map((d) => [d.id, d.name])],
    { width: 280, map: { get: (v) => v || "", set: (v) => v || null } });
  const nameOf = (list, id) => ((list || []).find((d) => d.id === id) || {}).name;
  S.ui.cameraName = nameOf(devs.cameras, s.webcamDeviceID);
  S.ui.micName = nameOf(devs.microphones, s.microphoneDeviceID);
  const speaker = subRow(h("div", "Speaker"), picker("settings.speakerDeviceID", devs.speakers));
  return [
    ...pageHeader("Media", "Audio and device sharing"),
    group(
      toggleCard("Audio", "Play sounds, music, and video audio from websites.", "settings.enableAudio", { glyph: 0xE767 }),
      s.enableAudio ? subRow(h("div", "Volume"), h("div.row", icon(0xE992), vol, icon(0xE995), volLabel)) : null),
    group(
      toggleCard("Share Webcam", "Let websites in this browser access your PC’s camera for video calls and meetings.", "settings.enableWebcam", { glyph: 0xE714 }),
      s.enableWebcam ? sub(cameraPreview(false)) : null,
      s.enableWebcam ? subRow(h("div", "Camera"), picker("settings.webcamDeviceID", devs.cameras)) : null,
      s.enableWebcam ? subRow(h("div", "Quality"), h("div.row",
        comboFor("settings.webcamQuality", QUALITIES, { width: 220 }),
        h("button.btn", { onclick: openEffects }, icon(0xE7E6), "Effects…", hasEffects ? h("span.dot", { style: { background: "var(--accent)", width: "6px", height: "6px" } }) : null))) : null),
    group(
      toggleCard("Share Microphone", "Let websites in this browser access your PC’s microphone for calls and voice input.", "settings.enableMicrophone", { glyph: 0xE720 }),
      s.enableMicrophone ? subRow(h("div", "Microphone"), picker("settings.microphoneDeviceID", devs.microphones)) : null,
      s.enableMicrophone ? subRow(h("div", "Input level"), micMeter()) : null,
      s.enableMicrophone ? speaker : null),
    // Neither shared: the speaker on its own (as macOS).
    !s.enableWebcam && !s.enableMicrophone
      ? card("Speaker", "Choose which speaker to use for audio output.", picker("settings.speakerDeviceID", devs.speakers), { glyph: 0xE7F5 })
      : null,
  ].filter(Boolean);
}

// The camera's effects (macOS's WebcamEffectsView): previews, then the effects.
function overlayCanvas(video, mirrored) {
  const c = h("canvas");
  const e = () => st().webcamEffects || {};
  let logo = null, logoSrc = null;
  const draw = () => {
    if (!c.isConnected) return;
    const w = (c.width = c.clientWidth * devicePixelRatio), hh = (c.height = c.clientHeight * devicePixelRatio);
    const g = c.getContext("2d");
    g.clearRect(0, 0, w, hh);
    const fx = e(), fs = (hh * (fx.fontSizePercent || 4.5)) / 100;
    g.font = `600 ${fs}px "Segoe UI Variable Display", "Segoe UI"`;
    g.textBaseline = "top";
    const pad = hh * 0.04;
    const shadowText = (t, x, y, color = "#fff") => { g.fillStyle = "rgba(0,0,0,.55)"; g.fillText(t, x + 2, y + 2); g.fillStyle = color; g.fillText(t, x, y); };
    if (fx.cityName || fx.timeZoneIdentifier) {
      let time = "";
      try { time = new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", timeZone: fx.timeZoneIdentifier || undefined }); } catch (_) {}
      if (fx.cityName) shadowText(fx.cityName.toUpperCase(), pad, pad);
      if (time) shadowText(time, pad, pad + fs * 1.25);
    }
    if (fx.displayName || fx.displayTitle) {
      g.font = `700 ${fs}px "Segoe UI"`;
      const nw = g.measureText(fx.displayName || "").width;
      g.font = `400 ${fs * 0.8}px "Segoe UI"`;
      const tw = g.measureText(fx.displayTitle || "").width;
      const bw = Math.max(nw, tw) + pad * 1.2, x = w - bw - pad, y = hh - pad - fs * 2.6;
      g.fillStyle = "rgba(0,0,0,.75)";
      g.fillRect(x, y, bw, fs * 1.4);
      g.fillStyle = "#fff";
      g.font = `700 ${fs}px "Segoe UI"`;
      g.fillText(fx.displayName || "", x + pad * 0.6, y + fs * 0.2);
      if (fx.displayTitle) {
        g.fillStyle = "rgba(255,255,255,.95)";
        g.fillRect(x, y + fs * 1.4, bw, fs * 1.15);
        g.fillStyle = "#000";
        g.font = `400 ${fs * 0.8}px "Segoe UI"`;
        g.fillText(fx.displayTitle, x + pad * 0.6, y + fs * 1.55);
      }
    }
    if (fx.logoPNGData) {
      if (logoSrc !== fx.logoPNGData) { logoSrc = fx.logoPNGData; logo = new Image(); logo.src = "data:image/png;base64," + fx.logoPNGData; }
      if (logo.complete && logo.naturalHeight) {
        const lh = hh * 0.09, lw = (logo.naturalWidth / logo.naturalHeight) * lh;
        g.drawImage(logo, w - pad - lw, pad, lw, lh);
      }
    }
    if (fx.faceSwapEnabled) {
      g.fillStyle = "rgba(196,43,28,.9)";
      g.fillRect(0, hh - fs * 1.3, w, fs * 1.3);
      g.fillStyle = "#fff";
      g.font = `600 ${fs * 0.7}px "Segoe UI"`;
      g.fillText("FACE SWAP ACTIVE", pad, hh - fs * 1.05);
    }
    requestAnimationFrame(draw);
  };
  requestAnimationFrame(draw);
  return c;
}

async function openEffects() {
  const s = st();
  const saved = JSON.parse(JSON.stringify(s.webcamEffects || {}));
  stopPreviews();
  const fx = () => s.webcamEffects;
  const body = h("div", { style: { display: "flex", flexDirection: "column", gap: "16px" } });
  let stream = null;
  const previews = h("div.previews");
  const mk = (mirrored, caption) => {
    const v = h("video", { autoplay: true, muted: true, playsInline: true, style: mirrored ? { transform: "scaleX(-1)" } : null });
    const box = h("div.preview", h("div.none", icon(0xE714), h("span", "No camera")));
    return { v, box, wrap: h("div", box, h("div.cap", caption)) };
  };
  const a = mk(true, "What you see"), b = mk(false, "What they see");
  previews.append(a.wrap, b.wrap);
  streamFor("video", S.ui.cameraName, { width: 1280, height: 720 }).then((st_) => {
    stream = st_;
    for (const x of [a, b]) { x.v.srcObject = st_; x.box.replaceChildren(x.v, overlayCanvas(x.v)); }
  }).catch(() => {
    for (const x of [a, b]) x.box.append(overlayCanvas(null));
  });
  const controls = h("div", { style: { display: "flex", flexDirection: "column", gap: "4px" } });
  const draw = () => {
    const f = fx();
    const tz = [["", "Select…"], null, ...CITIES.map(([n, z]) => [z, `${n} (${tzAbbrev(z)})`])];
    const logoRow = h("div.row",
      f.logoPNGData ? h("img.thumb", { src: "data:image/png;base64," + f.logoPNGData }) : null,
      f.logoPNGData ? h("button.btn", { onclick: () => { f.logoPNGData = null; draw(); } }, icon(0xE74D), "Remove") : null,
      h("button.btn", { onclick: async () => { const r = await pick("logo"); if (r) { f.logoPNGData = r.base64; draw(); } } }, icon(0xEB9F), f.logoPNGData ? "Replace…" : "Choose Image…"));
    const faceRow = f.faceSwapEnabled ? h("div.row",
      f.faceSwapImageData ? h("img.thumb.face", { src: "data:image/png;base64," + f.faceSwapImageData }) : null,
      f.faceSwapImageData ? h("button.btn", { onclick: () => { f.faceSwapImageData = null; draw(); } }, icon(0xE74D), "Remove") : null,
      h("button.btn", { onclick: async () => { const r = await pick("face"); if (r) { f.faceSwapImageData = r.base64; draw(); } } }, icon(0xE77B), f.faceSwapImageData ? "Replace…" : "Choose Face…")) : null;
    const dl = S.ui.models;
    controls.replaceChildren(
      card("City & Time", "Shows a city name and its current local time in the top-left corner.", h("div.row",
        textField("settings.webcamEffects.cityName", { placeholder: "City name", width: 150 }),
        combo(tz.map((o) => (o ? { value: o[0], label: o[1] } : { sep: true })), f.timeZoneIdentifier || "", (v) => { f.timeZoneIdentifier = v; draw(); }, { width: 220 }))),
      card("Name Badge", "Your name and title appear in the bottom-right corner, like a TV news anchor.", h("div", { style: { display: "flex", flexDirection: "column", gap: "6px" } },
        textField("settings.webcamEffects.displayName", { placeholder: "Display name", width: 250 }),
        textField("settings.webcamEffects.displayTitle", { placeholder: "Job title", width: 250 }))),
      card("Logo", "An image displayed in the top-right corner of the video.", logoRow),
      group(
        card("Face Swap", "Replace your face with another in the video feed. A red banner will indicate the effect is active.",
          h("div.toggle" + (f.faceSwapEnabled ? ".on" : ""), { role: "switch", tabindex: 0, onclick: () => faceSwapToggle(!f.faceSwapEnabled, draw) },
            h("span.state", f.faceSwapEnabled ? "On" : "Off"), h("span.switch"))),
        faceRow ? sub(faceRow) : null,
        dl ? sub(h("div.progress" + (dl.progress == null ? ".indeterminate" : ""), { style: { width: "220px" } }, h("div", { style: { width: Math.round((dl.progress || 0) * 100) + "%" } })),
          h("div.caption.secondary", "Downloading face swap models…")) : null,
        S.ui.modelsError ? sub(h("div.caption", { style: { color: "var(--danger)" } }, S.ui.modelsError)) : null));
  };
  S.ui.redrawEffects = draw;
  draw();
  body.append(previews, controls);
  const v = await dialog({ title: "Camera Effects", body, wide: true,
    buttons: [{ label: "Done", accent: true, value: true }, { label: "Cancel", value: false }] });
  if (stream) stream.getTracks().forEach((t) => t.stop());
  S.ui.redrawEffects = null;
  if (!v) s.webcamEffects = saved;
  render();
}
function tzAbbrev(z) {
  try {
    return new Intl.DateTimeFormat("en-US", { timeZone: z, timeZoneName: "short" }).formatToParts(new Date()).find((p) => p.type === "timeZoneName").value;
  } catch (_) { return ""; }
}
async function faceSwapToggle(on, redraw) {
  const f = st().webcamEffects;
  if (on && !S.env.faceModelsReady) {
    const v = await dialog({ title: "Download Face Swap Models?",
      body: "Face swap requires its AI models (about 745 MB). They will be downloaded from Hugging Face and stored locally.",
      buttons: [{ label: "Download", accent: true, value: true }, { label: "Cancel", value: false }] });
    if (!v) return;
    S.ui.models = { progress: null };
    S.ui.modelsError = null;
    redraw();
    host.post({ type: "downloadModels" });
    return;
  }
  f.faceSwapEnabled = on;
  redraw();
}
host.on("modelsProgress", (m) => {
  if (m.done) {
    S.ui.models = null;
    if (m.error) S.ui.modelsError = m.error;
    else { S.env.faceModelsReady = true; st().webcamEffects.faceSwapEnabled = true; }
  } else {
    S.ui.models = { progress: m.progress };
  }
  if (S.ui.redrawEffects) S.ui.redrawEffects();
});

// --- File Transfer ------------------------------------------------------------------
function fileTransfer() {
  const s = st(), vt = S.ui.vt;
  return [
    ...pageHeader("File Transfer", "Control file uploads and downloads between your PC and this browser"),
    toggleCard("File Upload", "Allow sending files from your PC to websites in this browser.", "settings.canUpload", { glyph: 0xE898 }),
    group(
      toggleCard("File Download", "Allow saving files from websites to your PC.", "settings.canDownload", { glyph: 0xE896 }),
      s.canDownload && S.env.features.virusTotal ? [
        subRow(h("div.card-text", h("div", "Scan Downloads with VirusTotal"), h("div.card-desc", "Automatically check downloaded files for viruses and malware before they reach your PC.")), toggle("settings.virusTotalEnabled")),
        s.virusTotalEnabled ? sub(h("div.row",
          textField("settings.virusTotalAPIKey", { placeholder: "VirusTotal API Key", password: true, width: 300 }),
          h("button.btn", { disabled: S.ui.vtBusy, onclick: verifyVT, style: { minWidth: "80px" } }, S.ui.vtBusy ? h("span.ring") : "Verify"),
          vt ? (vt.ok ? icon(0xE73E) : h("span", { title: vt.error, style: { color: "var(--danger)" } }, icon(0xEA39), " ", vt.error)) : null)) : null,
        s.virusTotalEnabled ? subRow(h("div.card-text", h("div", "Block Threats"), h("div.card-desc", "Automatically block files that VirusTotal identifies as malicious. Blocked files cannot be saved to your PC.")), toggle("settings.blockThreats")) : null,
        s.virusTotalEnabled ? subRow(h("div.card-text", h("div", "Block Unscannable Files"), h("div.card-desc", "Block files that could not be scanned by VirusTotal (too large, rate-limited, or unknown). When turned off, unscannable files can still be saved manually.")), toggle("settings.blockUnscannable")) : null,
      ] : null),
  ];
}
async function verifyVT() {
  const key = st().virusTotalAPIKey || "";
  if (!key) { S.ui.vt = { ok: false, error: "Enter an API key first." }; render(); return; }
  S.ui.vtBusy = true; S.ui.vt = null; render();
  const r = await host.ask({ type: "verifyVirusTotal", key });
  S.ui.vtBusy = false;
  S.ui.vt = r.ok ? { ok: true } : { ok: false, error: r.error || "The key was refused." };
  render();
}

// --- Host Isolation -------------------------------------------------------------------
function hostIsolation() {
  const s = st(), f = S.env.features;
  return [
    ...pageHeader("Host Isolation", "Control how this browser interacts with your PC"),
    toggleCard("Native Tabs", "Hide Chromium’s tab strip and address bar, and draw them as native Windows tabs instead (Microsoft Edge’s look). Tabs, favicons and the address bar appear in the window’s title bar — so the page uses the full window and the browser feels like a native Windows app.",
      "settings.nativeChrome", { disabled: s.extensionsEnabled, glyph: 0xE737 }),
    s.extensionsEnabled ? infobar("info", "Native Tabs is disabled because extensions are enabled. Disable extensions first to re-enable Native Tabs.") : null,
    toggleCard("Shared Clipboard", "Copy and paste text and images between your PC and this browser. When turned off, the browser’s clipboard is completely isolated.", "settings.enableClipboardSharing", { glyph: 0xE8C8 }),
    f.keyboardLayout ? toggleCard("Match Keyboard Layout", "Automatically switch the browser’s keyboard layout when you change it on your PC.", "settings.matchKeyboardLayout", { glyph: 0xE765 }) : null,
    f.passkeys ? toggleCard("Use Windows Hello Passkeys", "Sign in to websites using passkeys stored on your PC or a security key. Each request requires Windows Hello approval.", "settings.keychainPasskeys", { glyph: 0xE8D7 }) : null,
    toggleCard("Allow Printing", "When this is on, pressing Ctrl+P captures the current page as a PDF and opens it on your PC — so you can pick a real printer or save to a file from Windows’ print dialog.",
      "settings.allowPrinting", { disabled: !s.nativeChrome, glyph: 0xE749 }),
    !s.nativeChrome ? infobar("info", "Printing relies on the tab agent that ships with Native Tabs. Turn Native Tabs on first to enable printing.") : null,
  ].filter(Boolean);
}

// --- Network Isolation ----------------------------------------------------------------
function network() {
  const s = st(), f = S.env.features;
  if (!f.networkIsolation) {
    return [...pageHeader("Network Isolation", "Restrict which networks and ports this browser can reach"),
      infobar("info", "Sessions share your PC’s connection (NAT).")];
  }
  return [
    ...pageHeader("Network Isolation", "Restrict which networks and ports this browser can reach"),
    toggleCard("Isolate from Local Network", "Prevents this browser from reaching devices on your home or office network, like printers, NAS drives, or internal servers. Internet access is not affected.", "settings.isolateFromLAN", { glyph: 0xE839 }),
    group(
      toggleCard("Restrict Outgoing Ports", "Only allow the browser to connect on specific network ports. Useful for locking down which services the browser can reach.", "settings.restrictPorts", { glyph: 0xE72E }),
      s.restrictPorts ? sub(textField("settings.allowedPorts", { placeholder: "Allowed ports (e.g. 80, 443, 8000-9000)", width: 300 }),
        h("div.caption.secondary", "DNS (port 53) is always allowed. Separate ports with commas. Use a dash for ranges.")) : null),
  ];
}

// --- Privacy & Safety ---------------------------------------------------------------------
function privacy() {
  const presets = [{ value: "mac", label: "macOS" }, { value: "win", label: "Windows" }, { value: "", label: "Linux" }];
  const ua = st().userAgent;
  return [
    ...pageHeader("Privacy & Safety", "Control what this browser can access and share"),
    toggleCard("Block Malware Sites", "Blocks access to websites known to distribute viruses or steal information, using Cloudflare’s security DNS.", "settings.blockMalwareSites", { glyph: 0xEA18 }),
    card("AI Phishing Detection", "Analyzes pages with an AI model to catch scams and phishing before you act on them. When enabled, the page’s URL, visible text, and form structure are sent to a Bromure analysis server for scoring — data leaves the local VM.",
      toggle("settings.phishingWarning", { onset: phishingToggle }), { badge: "Beta", glyph: 0xE7BA }),
    toggleCard("Block Screen Capture", "Hides this browser window from screenshots, screen recordings, and screen sharing apps like Teams or Zoom.", "settings.blockScreenCapture", { glyph: 0xE7B3 }),
    toggleCard("Send Link to Other Session", "Adds a right-click menu option to send a web page link to another Bromure profile.", "settings.enableLinkSender", { glyph: 0xE71B }),
    card("User Agent", "How this browser identifies itself to websites. New profiles present as Chrome on Windows; a macOS or Windows identity also gets matching client hints. Leave blank to use Bromure’s Linux Chrome user agent.",
      combo([{ value: "?", label: "Presets" }, { sep: true }, ...presets], "?", (v) => {
        st().userAgent = v === "mac" ? S.env.macUserAgent : v === "win" ? S.env.windowsUserAgent : v === "" ? "" : ua;
        render();
      }, { width: 130 }), { column: false, glyph: 0xE7EF }),
  ].concat([h("div", { style: { marginTop: "4px" } }, textField("settings.userAgent", {
    multiline: true, rows: 2, mono: true,
    placeholder: "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36" }))]);
}
async function phishingToggle(on) {
  const s = st();
  if (!on) { s.phishingWarning = false; render(); return; }
  if (!s.persistent) {
    const v = await dialog({ title: "Enable data persistence?",
      body: "Phishing protection needs to remember which sites you’ve visited so it can detect suspicious look-alikes. This requires retaining browsing data between sessions.",
      buttons: [{ label: "Enable Both", accent: true, value: true }, { label: "Cancel", value: false }] });
    if (!v) return;
    s.persistent = true;
  }
  if (!S.env.phishingConsentAccepted) {
    const bullet = (g, t, x) => h("div.b", icon(g), h("div", h("div.body-strong", t), h("div.secondary", x)));
    const v = await dialog({ title: "AI Phishing Detection", wide: true, body: h("div", { style: { display: "flex", flexDirection: "column", gap: "14px" } },
      h("div.secondary", "Bromure can analyze pages with a large language model to flag scams and phishing attempts before you fall for them."),
      h("div.bullets",
        bullet(0xE724, "What gets sent", "When a page looks suspicious, Bromure sends the URL, the page’s visible text, form structure, and detected warning signals (e.g. look-alike domains, credential prompts) to the analysis server."),
        bullet(0xE774, "Where it goes", `Requests go to ${S.env.phishingHost}, operated by Bromure. This is a third-party server from the browser’s perspective — data leaves the local VM.`),
        bullet(0xE81C, "Retention", "Analysis requests may be logged for abuse prevention and model improvement. Don’t enable this on profiles that browse highly sensitive content."),
        bullet(0xE8D7, "Your choice", "You can turn this off at any time in Profile Settings → Privacy & Safety. It is disabled by default on every new profile.")),
      h("div.caption.secondary", "By clicking Accept, you agree to have the pages you browse in this profile analyzed by the Bromure phishing-detection service.")),
      buttons: [{ label: "Accept", accent: true, value: true }, { label: "Decline", value: false }] });
    if (!v) { render(); return; }
    S.env.phishingConsentAccepted = true;
    host.post({ type: "accept", what: "phishing" });
  }
  s.phishingWarning = true;
  render();
}

// --- Extensions ---------------------------------------------------------------------------
function extensions() {
  const s = st();
  const exts = s.userExtensions || (s.userExtensions = []);
  const custom = exts.filter((e) => !e.curated);
  const curatedRows = CURATED.map((c) => {
    const on = exts.some((e) => e.extensionID === c.extensionID && e.enabled);
    return h("div.list-row", icon(0xEA86), h("div.grow", c.name),
      h("div.toggle" + (on ? ".on" : ""), { role: "switch", tabindex: 0, onclick: () => {
        const i = exts.findIndex((e) => e.extensionID === c.extensionID);
        if (!on) { if (i >= 0) exts[i].enabled = true; else exts.push({ id: crypto.randomUUID().toUpperCase(), name: c.name, extensionID: c.extensionID, curated: true, enabled: true }); }
        else if (i >= 0) exts[i].enabled = false;
        render();
      } }, h("span.state", on ? "On" : "Off"), h("span.switch")));
  });
  const customRows = custom.map((e) => h("div.list-row", icon(0xEA86),
    h("div.grow", h("div", e.name), h("div.caption.secondary", e.extensionID)),
    h("div.toggle" + (e.enabled ? ".on" : ""), { role: "switch", tabindex: 0, onclick: () => { e.enabled = !e.enabled; render(); } }, h("span.state", e.enabled ? "On" : "Off"), h("span.switch")),
    h("button.btn.subtle.danger", { title: "Remove", onclick: () => { s.userExtensions = exts.filter((x) => x !== e); render(); } }, icon(0xE74D))));
  const u = S.ui;
  return [
    ...pageHeader("Extensions", "Add browser extensions to this profile"),
    card("Enable Extensions", "Extensions require Chrome's built-in toolbar. Enabling extensions will disable Native Tabs for this profile.",
      toggle("settings.extensionsEnabled", { onset: extensionsToggle }), { glyph: 0xEA86 }),
    s.extensionsEnabled ? [
      sectionLabel("Recommended"),
      group(card("Popular privacy and security extensions", "Toggling an extension will download it on first use.", null), sub(...curatedRows)),
      sectionLabel("Custom Extensions"),
      group(
        card("Chrome Web Store", "Add third-party extensions by pasting a Chrome Web Store URL. These extensions can access all browsing data within the session.",
          u.extField ? null : h("button.btn", { onclick: () => { u.extField = true; u.extURL = ""; u.extError = null; render(); } }, icon(0xE710), "Add Extension…")),
        sub(infobar("warning", "Custom extensions are not vetted by Bromure. Only install extensions you trust.")),
        customRows.length ? sub(...customRows) : null,
        u.extField ? sub(h("div.row",
          h("input.input.grow", { "data-k": "extURL", placeholder: "Chrome Web Store URL", value: u.extURL || "", oninput: (e) => { u.extURL = e.target.value; },
            onkeydown: (e) => { if (e.key === "Enter") addExtension(); } }),
          h("button.btn.accent", { onclick: addExtension }, "Add"),
          h("button.btn", { onclick: () => { u.extField = false; u.extError = null; render(); } }, "Cancel")),
          u.extError ? h("div.caption", { style: { color: "var(--danger)" } }, u.extError) : null) : null),
    ] : null,
  ].flat().filter(Boolean);
}
async function extensionsToggle(on) {
  const s = st();
  if (!on) { s.extensionsEnabled = false; render(); return; }
  if (s.nativeChrome) {
    const v = await dialog({ title: "Disable Native Tabs?",
      body: "Extensions require Chrome's native toolbar to display icons and popups. Native Tabs will be turned off for this profile.",
      buttons: [{ label: "Disable Native Tabs", accent: true, value: true }, { label: "Cancel", value: false }] });
    if (!v) return;
    s.nativeChrome = false;
  }
  s.extensionsEnabled = true;
  render();
}
function parseExtensionID(url) {
  const m = /chromewebstore\.google\.com\/detail\/([^/]+)\/([a-p]{32})/.exec(url);
  if (m) return { id: m[2], slug: m[1] };
  const bare = url.trim();
  return /^[a-p]{32}$/.test(bare) ? { id: bare, slug: null } : null;
}
async function addExtension() {
  const u = S.ui, s = st();
  u.extError = null;
  const r = parseExtensionID(u.extURL || "");
  if (!r) { u.extError = "Invalid Chrome Web Store URL. Expected format: chromewebstore.google.com/detail/.../EXTENSION_ID"; render(); return; }
  if ((s.userExtensions || []).some((e) => e.extensionID === r.id)) { u.extError = "This extension is already added."; render(); return; }
  // Its name, from the store's address (its words, capitalised).
  const name = r.slug ? decodeURIComponent(r.slug).split("-").map((w) => w.charAt(0).toUpperCase() + w.slice(1)).join(" ") : r.id;
  s.userExtensions.push({ id: crypto.randomUUID().toUpperCase(), name, extensionID: r.id, curated: false, enabled: true });
  u.extField = false;
  render();
}

// --- VPN & Ads ------------------------------------------------------------------------------
function vpnAds() {
  const s = st(), proxy = !!(s.proxyHost && s.proxyHost.trim());
  const modes = [["none", "No VPN"], ["cloudflareWarp", "Cloudflare WARP"], ["wireGuard", "WireGuard"], ["ikev2", "IKEv2"], ["openVPN", "OpenVPN"]];
  const seg = h("div.segmented" + (proxy ? ".disabled" : ""), modes.map(([v, l]) =>
    h("button.seg" + (s.vpnMode === v ? ".selected" : ""), { onclick: () => vpnMode(v) }, l)));
  const out = [
    ...pageHeader("VPN & Ads", "Network privacy and ad blocking"),
    proxy ? infobar("warning", "A custom proxy is configured in the Enterprise tab. VPN and ad blocking are disabled while a proxy is active.") : null,
  ];
  const head = card("VPN", "Choose a VPN to route browser traffic through an encrypted tunnel, hiding your IP address from websites.", null, { glyph: 0xEA18 });
  const subs = [sub(seg)];
  const auto = (path) => subRow(h("div.card-text", h("div", "Connect on Startup"), h("div.card-desc", CONNECT_ON_STARTUP)), toggle(path));
  if (s.vpnMode === "cloudflareWarp") subs.push(auto("settings.warpAutoConnect"));
  if (s.vpnMode === "wireGuard") {
    subs.push(sub(h("div.body-strong", "WireGuard Configuration"),
      h("div.caption.secondary", "Paste your WireGuard .conf file below, or use the import button to load it from disk."),
      textField("settings.wireGuardConfig", { multiline: true, rows: 8, mono: true }),
      h("div.row", { style: { justifyContent: "flex-end" } }, h("button.btn", { onclick: async () => { const r = await pick("wireguard"); if (r) { s.wireGuardConfig = r.text; render(); } } }, icon(0xE8E5), "Import .conf File…"))));
    subs.push(auto("settings.wireGuardAutoConnect"));
  }
  if (s.vpnMode === "ikev2") {
    const m = s.ikev2AuthMethod || "eap";
    subs.push(sub(h("div.body-strong", "IKEv2 Configuration"), h("div.form-grid",
      h("label", "Server address"), textField("settings.ikev2Server"),
      h("label", "Remote ID"), textField("settings.ikev2RemoteID", { placeholder: "Same as server if empty" }),
      h("label", { style: { fontWeight: 600, color: "var(--text)" } }, "Authentication"), h("span"),
      h("label", "User authentication"), h("div", comboFor("settings.ikev2AuthMethod", [["eap", "Username"], ["certificate", "Certificate"], ["psk", "None (PSK)"]], { width: 180 })),
      ...(m === "eap" ? [h("label", "Username"), textField("settings.ikev2Username"), h("label", "Password"), textField("$ikev2Password", { password: true })] : []),
      ...(m === "psk" ? [h("label", "Shared secret"), textField("$ikev2PSK", { password: true })] : []),
      ...(m === "certificate" ? [
        h("label", "Certificate"), h("div.row", h("span.grow" + (S.sec.ikev2CertName ? "" : ".secondary"), S.sec.ikev2CertName || "None"),
          h("button.btn", { onclick: async () => { const r = await pick("p12"); if (r) { S.sec.ikev2Cert = r.base64; S.sec.ikev2CertName = r.name; render(); } } }, "Select…")),
        h("label", "Passphrase"), textField("$ikev2CertPass", { password: true })] : []))));
    subs.push(sub(h("div.body-strong", "VPN Proxy"), h("div.caption.secondary", "Route browser traffic through an HTTP proxy reachable inside the VPN tunnel."),
      h("div.row", textField("settings.ikev2ProxyHost", { placeholder: "Hostname" }), textField("settings.ikev2ProxyPort", { placeholder: "Port", width: 90, number: true })),
      s.ikev2ProxyHost ? h("div.row", textField("settings.ikev2ProxyUsername", { placeholder: "Username" }), textField("settings.ikev2ProxyPassword", { placeholder: "Password", password: true })) : null));
    subs.push(subRow(h("div.card-text", h("div", "Use VPN DNS"), h("div.card-desc", "Use DNS servers pushed by the IKEv2 gateway, preventing DNS leaks outside the tunnel.")), toggle("settings.ikev2UseDNS")));
    subs.push(auto("settings.ikev2AutoConnect"));
  }
  if (s.vpnMode === "openVPN") {
    subs.push(sub(h("div.body-strong", "OpenVPN Configuration"),
      h("div.caption.secondary", "Paste your .ovpn file below, or use the import button to load it from disk. Certificates and keys can be inlined in the file."),
      textField("settings.openVPNConfig", { multiline: true, rows: 8, mono: true }),
      h("div.row", { style: { justifyContent: "flex-end" } }, h("button.btn", { onclick: async () => { const r = await pick("ovpn"); if (r) { s.openVPNConfig = r.text; render(); } } }, icon(0xE8E5), "Import .ovpn File…"))));
    subs.push(sub(h("div.body-strong", "Credentials"), h("div.caption.secondary", "Only needed when your config uses username/password (auth-user-pass). Leave blank for certificate-only configs."),
      h("div.form-grid", h("label", "Username"), textField("settings.openVPNUsername"), h("label", "Password"), textField("$openVPNPassword", { password: true }))));
    subs.push(auto("settings.openVPNAutoConnect"));
  }
  out.push(group(head, ...subs));
  out.push(toggleCard("Block Ads", "Blocks ads and tracking scripts from loading on websites. This can make pages load faster and protects your privacy.", "settings.enableAdBlocking", { disabled: proxy, glyph: 0xE8F8 }));
  return out.filter(Boolean);
}
async function vpnMode(v) {
  const s = st();
  if (v === "cloudflareWarp" && !S.env.warpEULAAccepted) {
    const body = h("div", { style: { display: "flex", flexDirection: "column", gap: "12px" } },
      h("div.secondary", "Bromure can route your VM traffic through Cloudflare’s encrypted WARP network for additional privacy and security."),
      h("div.eula", S.env.warpEULA || ""),
      h("div.caption.secondary", "By clicking Accept, you agree to the Cloudflare Application Terms of Service and Privacy Policy."));
    const ok = await dialog({ title: "Cloudflare WARP", body, wide: true, buttons: [{ label: "Accept", accent: true, value: true }, { label: "Decline", value: false }] });
    if (!ok) return;
    S.env.warpEULAAccepted = true;
    host.post({ type: "accept", what: "warp" });
  }
  s.vpnMode = v;
  render();
}

// --- Enterprise -----------------------------------------------------------------------------
function enterprise() {
  const s = st(), u = S.ui;
  const cas = s.rootCAs || (s.rootCAs = []);
  return [
    ...pageHeader("Enterprise", "Settings for managed environments"),
    group(card("Google Workspace Management", "Enroll this profile’s browser with Chrome Enterprise Core so your Google Workspace admin can manage it. Paste the enrollment token from the Admin console (Devices → Chrome → Managed browsers). Requires Google Chrome.", null, { glyph: 0xE821 }),
      sub(textField("settings.chromeEnrollmentToken", { placeholder: "Enrollment token" }),
        s.chromeEnrollmentToken && s.browser === "chrome" ? h("div.row.caption.secondary", h("span", { style: { color: "var(--success-icon)" } }, icon(0xE73E)), "Sessions will enroll as a managed Google Chrome browser.") : null)),
    group(card("HTTP Proxy", "Route all browser traffic through a corporate proxy server. When a proxy is configured, VPN and ad blocking are automatically disabled.", null, { glyph: 0xE968 }),
      sub(h("div.row",
        h("div.grow", textField("settings.proxyHost", { placeholder: "Hostname", width: null, onblur: validateProxy })),
        textField("settings.proxyPort", { placeholder: "Port", width: 90, number: true })),
        u.proxyChecking ? h("div.row.caption.secondary", h("span.ring"), "Resolving…") : u.proxyError ? h("div.caption", { style: { color: "var(--danger)" } }, u.proxyError) : null,
        s.proxyHost ? h("div.row", textField("settings.proxyUsername", { placeholder: "Username" }), textField("settings.proxyPassword", { placeholder: "Password", password: true })) : null)),
    group(card("Root Certificates", "Install custom root CA certificates so the browser trusts your organization’s internal websites and services. Accepts PEM, DER, CRT, and CER files.",
      h("button.btn", { onclick: addCertificate }, icon(0xE710), "Add Certificate…"), { glyph: 0xEB95 }),
      cas.length ? sub(...cas.map((ca) => h("div.list-row", icon(0xE8A5),
        h("div.grow", h("div", ca.name), h("div.caption.secondary", (S.env.caSummaries || {})[ca.id] || "Certificate")),
        h("button.btn.subtle.danger", { title: "Remove", onclick: () => { s.rootCAs = cas.filter((x) => x !== ca); render(); } }, icon(0xE74D))))) : null,
      u.caError ? sub(h("div.caption", { style: { color: "var(--danger)" } }, u.caError)) : null),
  ];
}
async function addCertificate() {
  S.ui.caError = null;
  const r = await host.ask({ type: "pick", kind: "ca" });
  if (r.cancelled) return;
  if (r.error) { S.ui.caError = r.error; render(); return; }
  const s = st();
  for (const ca of r.certificates || []) {
    s.rootCAs.push({ id: ca.id, name: ca.name, pem: ca.pem });
    S.env.caSummaries = { ...(S.env.caSummaries || {}), [ca.id]: ca.summary };
  }
  if (r.errors && r.errors.length) S.ui.caError = r.errors.join("\n");
  render();
}
async function validateProxy() {
  const host_ = (st().proxyHost || "").trim();
  if (!host_) { S.ui.proxyError = null; render(); return; }
  S.ui.proxyChecking = true; render();
  const r = await host.ask({ type: "resolve", host: host_ });
  S.ui.proxyChecking = false;
  S.ui.proxyError = r.ok ? null : `Cannot resolve “${host_}” — check the hostname`;
  render();
}

// --- Advanced ----------------------------------------------------------------------------------
function advanced() {
  const s = st(), f = S.env.features;
  const out = [...pageHeader("Advanced", "Additional options for power users")];
  if (f.automation) {
    out.push(toggleCard("Allow Automation", "Let external tools (Claude Code, Puppeteer, Playwright) create browser sessions and control this profile remotely. When turned off, this profile is hidden from the automation API.", "settings.allowAutomation", { glyph: 0xE943 }));
    if (s.allowAutomation && !S.env.automationEnabled)
      out.push(infobar("warning", "The automation server is currently off. Turn it on from Bromure’s icon in the notification area (Automation server)."));
  }
  if (f.recording) {
    const levels = [[0, "Disabled"], [1, "Basic — URLs only"], [2, "Headers — URLs + headers + POST data"], [3, "Full — URLs + headers + response bodies"]];
    out.push(group(card("Session Recording", "Record all HTTP requests made during this browsing session. Useful for analyzing what a suspicious link does behind the scenes. When the session ends, you can save or discard the recording.",
      comboFor("settings.traceLevel", levels, { width: 300 }), { glyph: 0xE7C8 }),
      s.traceLevel === 2 ? sub(infobar("warning", "This level captures POST data which may include passwords, tokens, and form submissions in clear text.")) : null,
      s.traceLevel === 3 ? sub(infobar("error", "Full capture records all request and response bodies including passwords, authentication tokens, personal data, and any sensitive content transmitted over the network. Use only for security analysis of untrusted links.")) : null,
      s.traceLevel ? subRow(h("div.card-text", h("div", "Start Recording Automatically"), h("div.card-desc", "Begin capturing requests as soon as the session opens. When off, recording starts only when you click the record button in the title bar.")), toggle("settings.traceAutoStart")) : null));
  }
  if (s.persistent) {
    out.push(card("Encrypt Browsing Data", "Encrypts all saved browsing data on your PC’s disk using LUKS. The encryption key is protected for your Windows account (DPAPI). If you lose the key, your data cannot be recovered.",
      toggle("settings.encryptOnDisk", { onset: encryptToggle }), { glyph: 0xE72E }));
  } else {
    out.push(card("Encryption", "Turn on “Retain Browsing Data” in General to access disk encryption options.", null, { glyph: 0xE72E }));
  }
  return out;
}
async function encryptToggle(on) {
  if (S.env.profileDiskExists) {
    const v = await dialog({ title: on ? "Enable encryption?" : "Disable encryption?",
      body: "Changing the encryption setting will delete all existing browsing data for this profile. This cannot be undone.",
      buttons: [{ label: "Delete data and continue", accent: true, danger: true, value: true }, { label: "Cancel", value: false }] });
    if (!v) return;
    const r = await host.ask({ type: "deleteData" });
    if (!r.ok) return;
    S.env.profileDiskExists = false;
  }
  st().encryptOnDisk = on;
  render();
}

const PAGES = {
  general, performance: performance_, media, fileTransfer, hostIsolation, network, privacy,
  extensions, vpnAds, enterprise, advanced,
};

// --- Save / cancel -------------------------------------------------------------------------------
async function save() {
  const s = st();
  if (S.env.features.virusTotal && s.virusTotalEnabled && !(s.virusTotalAPIKey || "")) {
    await dialog({ title: "VirusTotal API Key Required", body: "Enter a VirusTotal API key to enable download scanning. You can get a free key at:\nhttps://www.virustotal.com/gui/join-us",
      buttons: [{ label: "OK", accent: true }] });
    select("fileTransfer");
    return;
  }
  if (!S.p.name.trim()) { select("general"); return; }
  stopPreviews();
  const r = await host.ask({ type: "save", profile: S.p, secrets: S.sec });
  if (r.error) await dialog({ title: "Couldn’t save", body: r.error, buttons: [{ label: "OK", accent: true }] });
}
function cancel() { stopPreviews(); host.post({ type: "close" }); }
host.on("closeRequested", cancel);
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && !document.querySelector(".smoke") && !openFlyout) cancel();
  if (e.key === "s" && e.ctrlKey && !S.env.readOnly) { e.preventDefault(); save(); }
});

host.on("init", (m) => {
  S.p = m.profile;
  S.sec = m.secrets || {};
  S.env = m.env || {};
  S.env.features = S.env.features || {};
  S.cat = m.category || "general";
  if (!S.p.settings.webcamEffects) S.p.settings.webcamEffects = {};
  render();
  if (S.env.readOnly) document.querySelectorAll("#content input, #content textarea, #content button").forEach((e) => (e.disabled = true));
});
host.on("profileDisk", (m) => { S.env.profileDiskExists = m.exists; S.env.hasActiveSession = m.active; render(); });
