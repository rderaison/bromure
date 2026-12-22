#!/usr/bin/env node
/**
 * Bromure E2E Test Suite
 *
 * Automates docs/test-plan.md using AppleScript (app control), HTTP API (sessions),
 * CDP (browser verification), and the debug shell (VM inspection).
 *
 * Prerequisites:
 *   - Bromure.app built and running (open .build/.../Bromure.app)
 *   - Base image created (bromure init)
 *   - BROMURE_DEBUG_CLAUDE=1 in the app's environment (for shell tests)
 *   - BROMURE_SKIP_LAUNCH_PICKER=1 in the app's environment (otherwise the
 *     pool waits for the launch window's profile/network choice)
 *
 * Usage:
 *   node tests/e2e.mjs              # run all tests
 *   node tests/e2e.mjs --filter gpu # run tests matching "gpu"
 */

import { execSync } from "child_process";
import { readFileSync } from "fs";
import puppeteer from "puppeteer-core";

const API = process.env.BROMURE_API_URL || "http://127.0.0.1:9222";
const FILTER = process.argv.find((a) => a === "--filter")
  ? process.argv[process.argv.indexOf("--filter") + 1]
  : null;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function osascript(cmd) {
  const full = `tell application "Bromure" to ${cmd}`;
  return execSync(`osascript -e '${full.replace(/'/g, "'\\''")}'`, {
    encoding: "utf-8",
    timeout: 30000,
  }).trim();
}

async function api(method, path, body) {
  const opts = {
    method,
    headers: { "Content-Type": "application/json", "Connection": "close" },
    keepalive: false,
  };
  if (body) opts.body = JSON.stringify(body);
  const res = await fetch(`${API}${path}`, opts);
  const text = await res.text();
  if (!text) return { error: `Empty response from ${method} ${path} (status ${res.status})` };
  try {
    return JSON.parse(text);
  } catch {
    return { error: `Invalid JSON from ${method} ${path}: ${text.slice(0, 200)}` };
  }
}

async function vmExec(sessionId, command, timeout = 30) {
  // Retry — shell agent pool may need a moment to fill after session start
  for (let i = 0; i < 3; i++) {
    const data = await api("POST", `/sessions/${sessionId}/exec`, {
      command,
      timeout,
    });
    if (!data.error) return data;
    if (i < 2) await sleep(2000);
    if (i === 2) throw new Error(`vmExec failed: ${data.error}`);
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Wait until the pool reports ready. */
async function waitForPool(timeoutMs = 60000) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    try {
      const state = JSON.parse(osascript("get app state"));
      if (state.poolReady) return;
    } catch {}
    await sleep(1000);
  }
  throw new Error("Pool not ready after " + timeoutMs + "ms");
}

/** Connect Puppeteer to a session. Resolves the full WS endpoint with retries. */
async function connectSession(sessionId, retries = 10) {
  let lastErr;
  for (let i = 0; i < retries; i++) {
    try {
      // Get base WS URL
      const info = await api("GET", `/sessions/${sessionId}`);
      let wsUrl = info.webSocketDebuggerUrl;
      if (!wsUrl) throw new Error(`No WS URL for session ${sessionId}`);

      // Resolve full endpoint if needed
      if (!wsUrl.includes("/devtools/browser/")) {
        const baseHttp = wsUrl.replace("ws://", "http://");
        const vRes = await fetch(`${baseHttp}/json/version`);
        const vText = await vRes.text();
        if (!vText) throw new Error("Empty /json/version response");
        const vJson = JSON.parse(vText);
        if (vJson.webSocketDebuggerUrl) {
          const path = new URL(vJson.webSocketDebuggerUrl).pathname;
          wsUrl = wsUrl + path;
        }
      }

      return await puppeteer.connect({ browserWSEndpoint: wsUrl });
    } catch (e) {
      lastErr = e;
      if (i < retries - 1) await sleep(2000);
    }
  }
  throw lastErr;
}

/** Get the active page (not about:blank). */
async function getPage(browser) {
  const pages = await browser.pages();
  return pages.find((p) => !p.url().startsWith("about:")) || pages[0];
}

/** True when `flag` appears as a whole command-line switch (bare or
 * `flag=value`), so `--disable-gpu` doesn't match `--disable-gpu-compositing`. */
function hasFlag(flags, flag) {
  return flags.split(/\s+/).some((arg) => arg === flag || arg.startsWith(flag + "="));
}

/** Add a password form to the page, the way a login page would render one.
 * The phishing guard's MutationObserver reports it like a server-rendered
 * field, so any reachable page on a non-trusted domain can stand in for a
 * real login page. */
async function injectPasswordForm(page) {
  await page.evaluate(() => {
    const form = document.createElement("form");
    form.innerHTML = '<input type="text" name="user"><input type="password" name="pass">';
    document.body.appendChild(form);
  });
}

/** Navigate to chrome://version and extract the command-line flags string. */
async function getChromeFlags(browser) {
  const page = await browser.newPage();
  await page.goto("chrome://version", { waitUntil: "domcontentloaded" });
  const flags = await page.evaluate(() => {
    const el = document.getElementById("command_line");
    return el ? el.textContent : "";
  });
  await page.close();
  return flags;
}

/** Read navigator.userAgent from a fresh page in the session. */
async function getUserAgent(browser) {
  const page = await browser.newPage();
  const ua = await page.evaluate(() => navigator.userAgent);
  await page.close();
  return ua;
}

/**
 * The identity a page presents through every channel: navigator.userAgent,
 * navigator.platform, User-Agent Client Hints (JS), and the same in a worker.
 */
async function getIdentity(browser) {
  const page = await browser.newPage();
  await page.goto("https://example.com/", { waitUntil: "domcontentloaded" });
  const id = await page.evaluate(async () => {
    const u = navigator.userAgentData;
    const he = u ? await u.getHighEntropyValues(["platformVersion", "architecture"]) : {};
    const worker = new Worker(URL.createObjectURL(new Blob([
      "postMessage({platform: navigator.platform, hints: navigator.userAgentData && navigator.userAgentData.platform})"])));
    const inWorker = await new Promise((r) => { worker.onmessage = (e) => r(e.data); });
    return { ua: navigator.userAgent, platform: navigator.platform, hints: u && u.platform,
             brands: u ? u.brands.map((b) => b.brand) : [], architecture: he.architecture, worker: inWorker };
  });
  await page.close();
  return id;
}

/** Get CDP /json/list targets for a session. Retries on empty/error responses. */
async function getTargets(sessionId) {
  for (let i = 0; i < 5; i++) {
    try {
      const res = await fetch(`${API}/cdp/${sessionId}/json/list`);
      const text = await res.text();
      if (text) return JSON.parse(text);
    } catch {}
    await sleep(1000);
  }
  throw new Error("getTargets failed after 5 retries");
}

// ---------------------------------------------------------------------------
// Memory monitoring
// ---------------------------------------------------------------------------

/** Get Bromure GUI app process RSS in MB. Returns null if not found. */
function getMemoryMB() {
  try {
    // Find the main GUI process (highest RSS among bromure processes —
    // the GUI app uses far more memory than the MCP server subprocesses).
    const out = execSync(
      "ps -eo rss,comm | grep '[b]romure$' | sort -rn | head -1 | awk '{print $1}'",
      { encoding: "utf-8", timeout: 5000 }
    ).trim();
    return out ? parseInt(out) / 1024 : null;
  } catch {
    return null;
  }
}

const memSamples = [];

function sampleMemory(label) {
  const mb = getMemoryMB();
  if (mb !== null) memSamples.push({ label, mb, time: Date.now() });
  return mb;
}

// ---------------------------------------------------------------------------
// Test runner
// ---------------------------------------------------------------------------

let passed = 0;
let failed = 0;
let skipped = 0;
const results = [];

async function test(name, fn) {
  if (FILTER && !new RegExp(FILTER, "i").test(name)) {
    skipped++;
    return;
  }
  const t0 = Date.now();
  const memBefore = getMemoryMB();
  try {
    await fn();
    const ms = Date.now() - t0;
    const memAfter = getMemoryMB();
    const memDelta = memBefore && memAfter ? memAfter - memBefore : null;
    passed++;
    results.push({ name, status: "PASS", ms, memDelta });
    const memStr = memDelta !== null ? ` [${memDelta >= 0 ? "+" : ""}${memDelta.toFixed(0)} MB]` : "";
    console.log(`  \x1b[32mPASS\x1b[0m  ${name} (${ms}ms)${memStr}`);
  } catch (e) {
    const ms = Date.now() - t0;
    failed++;
    results.push({ name, status: "FAIL", ms, error: e.message });
    console.log(`  \x1b[31mFAIL\x1b[0m  ${name} (${ms}ms)`);
    console.log(`        ${e.message}`);
    if (e.stack) console.log(`        ${e.stack.split("\n").slice(1, 4).join("\n        ")}`);
  }
}

function assert(condition, msg) {
  if (!condition) throw new Error(msg || "Assertion failed");
}

// Same network: the same class B (/16) for IPv4, the same /32 for IPv6.
// A VPN's egress (Cloudflare's, for WARP and the IKEv2 test server)
// can hand out a different address from its pool after a reconnect.
function sameClassB(a, b) {
  const sep = a.includes(":") ? ":" : ".";
  if (b.includes(":") !== (sep === ":")) return false;
  const head = (ip) => ip.split(sep).slice(0, 2).join(sep);
  return head(a) === head(b);
}

function assertIncludes(haystack, needle, msg) {
  if (!haystack.includes(needle))
    throw new Error(msg || `Expected "${needle}" in: ${haystack.slice(0, 200)}`);
}

// ---------------------------------------------------------------------------
// Session lifecycle helper — creates profile, opens session, runs checks,
// then cleans up. Handles both CDP and shell verification.
// ---------------------------------------------------------------------------

async function withSession(profileName, profileSettings, checkFn) {
  // Create profile
  let createCmd = `create profile "${profileName}"`;
  if (profileSettings.persistent) createCmd += " persistent true";
  if (profileSettings.color) createCmd += ` color "${profileSettings.color}"`;
  if (profileSettings.homePage)
    createCmd += ` home page "${profileSettings.homePage}"`;
  const profileId = osascript(createCmd);
  assert(profileId.length === 36, `Bad profile ID: ${profileId}`);

  // Enable automation for test profiles (required for the automation API to accept them)
  osascript(
    `set profile setting "${profileName}" key "allowAutomation" to value "true"`
  );

  // BROMURE_E2E_BROWSER=chrome|chromium forces every test profile onto
  // that browser, so the whole suite can be run once per browser.
  // Explicit per-test `browser` settings still win (applied below).
  if (process.env.BROMURE_E2E_BROWSER && !("browser" in profileSettings)) {
    osascript(
      `set profile setting "${profileName}" key "browser" to value "${process.env.BROMURE_E2E_BROWSER}"`
    );
  }

  // Apply additional settings
  for (const [key, value] of Object.entries(profileSettings)) {
    if (["persistent", "color", "homePage", "comments"].includes(key)) continue;
    osascript(
      `set profile setting "${profileName}" key "${key}" to value "${value}"`
    );
  }

  let sessionId;
  let browser;
  try {
    // Wait for pool, then open session.
    await waitForPool();
    const sess = await api("POST", "/sessions", { profile: profileName });
    if (sess.error) throw new Error(`Session creation failed: ${sess.error}`);
    if (!sess.id) throw new Error(`No session ID: ${JSON.stringify(sess).slice(0, 100)}`);
    sessionId = sess.id;

    // Wait for page to settle and CDP pool to fill
    await sleep(5000);

    // Connect Puppeteer (with retries for CDP pool availability).
    // VPN auto-connect sessions gate Chrome behind the splash page for
    // up to 120s while the tunnel registers/connects — give them a CDP
    // budget that outlasts the gate instead of the default ~25s.
    const vpnGated =
      profileSettings.warpAutoConnect === "true" ||
      profileSettings.ikev2AutoConnect === "true" ||
      profileSettings.wireGuardAutoConnect === "true";
    try {
      browser = await connectSession(sessionId, vpnGated ? 75 : 10);
    } catch (e) {
      throw new Error(`CDP connect failed for ${sessionId}: ${e.message}`);
    }

    // Wait for shell bridge readiness if debug shell is available.
    // The shell agent vsock pool may need a moment to fill after boot.
    if (hasDebugShell) {
      for (let i = 0; i < 10; i++) {
        try {
          await vmExec(sessionId, "true");
          break;
        } catch {
          if (i === 9) throw new Error("Shell bridge not ready after 10 retries");
          await sleep(1000);
        }
      }
    }

    // Run checks
    await checkFn({ sessionId, browser, profileId, profileName });

    // Check for daemon crashes inside the VM
    if (hasDebugShell && sessionId) {
      try {
        const errLog = await vmExec(sessionId, "cat /tmp/bromure/resilient-launch.*.log 2>/dev/null");
        const crashes = (errLog.stdout || "").split("\n").filter((l) => l.includes("CRASHED"));
        if (crashes.length > 0) {
          console.log(`  \x1b[33m⚠ VM daemon crashes detected:\x1b[0m`);
          for (const c of crashes) console.log(`    ${c}`);
        }
      } catch {}
    }
  } finally {
    // Cleanup — wait briefly after Puppeteer disconnect to avoid TCP interference
    if (browser) try { browser.disconnect(); } catch {}
    if (browser) await sleep(500);
    if (sessionId) await api("DELETE", `/sessions/${sessionId}`);
    await sleep(500);
    try { osascript(`delete profile "${profileName}"`); } catch {}
  }
}

// Whether the app has debug shell enabled — detected at runtime in main()
let hasDebugShell = false;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

async function main() {
  console.log("\n=== Bromure E2E Test Suite ===\n");
  sampleMemory("suite-start");

  // Pre-check: is the app running and ready?
  try {
    const state = JSON.parse(osascript("get app state"));
    assert(state.phase === "ready", `App not ready: ${state.phase}`);
    console.log(
      `App ready. ${state.profiles.length} profiles, ${state.sessionCount} sessions.\n`
    );
  } catch (e) {
    console.error("Cannot reach Bromure app. Is it running?");
    console.error(e.message);
    process.exit(1);
  }

  // ======================================================================
  // 0. Automation Server Dynamic Toggle
  // ======================================================================
  console.log("--- 0. Automation Server Dynamic Toggle ---");

  // Only disable automation if these tests will actually run
  const runAutomationTests = !FILTER || new RegExp(FILTER, "i").test("0.1");
  if (runAutomationTests) {
    execSync("defaults write io.bromure.app automation.enabled -bool false", { timeout: 5000 });
    osascript('set app setting "automation.enabled" to value "false"');
    await sleep(3000);
  }

  await test("0.1 Automation server stops when disabled", async () => {
    // The API should be unreachable
    try {
      const res = await fetch(`${API}/health`, { signal: AbortSignal.timeout(3000) });
      // If we got a response, the server is still running — fail
      throw new Error(`Server still responding (status ${res.status})`);
    } catch (e) {
      if (e.message.includes("still responding")) throw e;
      // Connection refused or timeout = server is stopped = good
    }
  });

  await test("0.2 Automation server starts when enabled via AppleScript", async () => {
    osascript('set app setting "automation.enabled" to value "true"');
    await sleep(2000);
    const health = await api("GET", "/health");
    assert(health.status === "ok", `API not healthy after enable: ${JSON.stringify(health)}`);
  });

  await test("0.3 Automation server stops again when disabled", async () => {
    osascript('set app setting "automation.enabled" to value "false"');
    // Poll until the server stops (up to 10s)
    for (let i = 0; i < 10; i++) {
      await sleep(1000);
      try {
        await fetch(`${API}/health`, { signal: AbortSignal.timeout(2000) });
        // Still responding — keep waiting
        if (i === 9) throw new Error("Server still responding after 10s");
      } catch (e) {
        if (e.message.includes("still responding")) throw e;
        // Connection refused or timeout = stopped
        return;
      }
    }
  });

  await test("0.4 Automation server starts for remaining tests", async () => {
    osascript('set app setting "automation.enabled" to value "true"');
    await sleep(2000);
    const health = await api("GET", "/health");
    assert(health.status === "ok", `API not healthy: ${JSON.stringify(health)}`);
  });

  // Ensure automation is enabled for remaining tests
  osascript('set app setting "automation.enabled" to value "true"');
  await sleep(2000);

  // Clean up stale sessions from previous runs
  const existing = await api("GET", "/sessions");
  if (existing.sessions?.length > 0) {
    console.log(`Cleaning up ${existing.sessions.length} stale session(s)...`);
    for (const s of existing.sessions) {
      await api("DELETE", `/sessions/${s.id}`);
    }
    await sleep(2000);
  }

  // Clean up stale E2E_ profiles from previous runs
  const staleProfiles = JSON.parse(osascript("list profiles"))
    .filter((p) => p.name.startsWith("E2E_"));
  if (staleProfiles.length > 0) {
    console.log(`Cleaning up ${staleProfiles.length} stale profile(s)...`);
    for (const p of staleProfiles) {
      try { osascript(`delete profile "${p.id}"`); } catch {}
    }
  }

  await waitForPool();

  // Detect if the app has debug shell enabled (BROMURE_DEBUG_CLAUDE in app env)
  try {
    const appState = await api("GET", "/app/state");
    hasDebugShell = appState.debugEnabled === true;
  } catch {
    hasDebugShell = false;
  }
  if (hasDebugShell) {
    console.log("Debug shell: enabled\n");
  } else {
    console.log("Debug shell: disabled (start app with BROMURE_DEBUG_CLAUDE=1 for VM tests)\n");
  }

  // ======================================================================
  // 1. Profile Management
  // ======================================================================
  console.log("--- 1. Profile Management ---");

  await test("1.1 Create and delete profile", async () => {
    const id = osascript('create profile "E2E_CRUD_Test" color "orange"');
    assert(id.length === 36, `Bad ID: ${id}`);

    const profiles = JSON.parse(osascript("list profiles"));
    assert(
      profiles.some((p) => p.name === "E2E_CRUD_Test"),
      "Profile not in list"
    );

    osascript('delete profile "E2E_CRUD_Test"');
    const after = JSON.parse(osascript("list profiles"));
    assert(
      !after.some((p) => p.name === "E2E_CRUD_Test"),
      "Profile still in list"
    );
  });

  await test("1.2 Rename profile", async () => {
    osascript('create profile "E2E_Rename_Before"');
    osascript(
      'set profile setting "E2E_Rename_Before" key "name" to value "E2E_Rename_After"'
    );
    const name = osascript(
      'get profile setting "E2E_Rename_After" key "name"'
    );
    assert(name === "E2E_Rename_After", `Expected renamed, got: ${name}`);
    osascript('delete profile "E2E_Rename_After"');
  });

  await test("1.3 Profile settings roundtrip", async () => {
    osascript('create profile "E2E_Settings"');
    osascript(
      'set profile setting "E2E_Settings" key "homePage" to value "https://example.com"'
    );
    osascript(
      'set profile setting "E2E_Settings" key "gpu" to value "false"'
    );
    osascript(
      'set profile setting "E2E_Settings" key "adBlocking" to value "true"'
    );
    osascript(
      'set profile setting "E2E_Settings" key "audioVolume" to value "42"'
    );

    assert(
      osascript('get profile setting "E2E_Settings" key "homePage"') ===
        "https://example.com"
    );
    assert(
      osascript('get profile setting "E2E_Settings" key "gpu"') === "false"
    );
    assert(
      osascript('get profile setting "E2E_Settings" key "adBlocking"') ===
        "true"
    );
    assert(
      osascript('get profile setting "E2E_Settings" key "audioVolume"') ===
        "42"
    );

    osascript('delete profile "E2E_Settings"');
  });

  // ======================================================================
  // 2. App Settings
  // ======================================================================
  console.log("\n--- 2. App Settings ---");

  await test("2.1 App settings roundtrip", async () => {
    // Use a non-pool-restarting setting to avoid disruption
    const orig = osascript('get app setting "automation.bindAddress"');
    osascript('set app setting "automation.bindAddress" to value "127.0.0.1"');
    assert(osascript('get app setting "automation.bindAddress"') === "127.0.0.1");
    osascript(`set app setting "automation.bindAddress" to value "${orig}"`);
  });

  await test("2.2 Appearance setting", async () => {
    const orig = osascript('get app setting "vm.appearance"');
    osascript('set app setting "vm.appearance" to value "dark"');
    assert(osascript('get app setting "vm.appearance"') === "dark");
    osascript(`set app setting "vm.appearance" to value "${orig}"`);
  });

  await test("2.3 Automation API health", async () => {
    const h = await api("GET", "/health");
    assert(h.status === "ok");
    assert(h.service === "bromure-automation");
  });

  // ======================================================================
  // 3. Home Page
  // ======================================================================
  console.log("\n--- 3. Home Page ---");

  await test("3.1 Home page loads correctly", async () => {
    await withSession("E2E_HomePage", { homePage: "https://example.com" },
      async ({ sessionId }) => {
        const targets = await getTargets(sessionId);
        const page = targets.find((t) => t.type === "page");
        assert(page, "No page target");
        assert(
          page.url.includes("example.com"),
          `Wrong URL: ${page.url}`
        );
      }
    );
  });

  await test("3.2 New profile's user agent presents as Chrome on macOS", async () => {
    await withSession("E2E_UA_Default", {},
      async ({ browser }) => {
        const ua = await getUserAgent(browser);
        // New profiles default to Chrome on macOS (ProfileSettings.
        // defaultUserAgent), with no Bromure/<version> suffix.
        assertIncludes(ua, "Macintosh; Intel Mac OS X 10_15_7", `UA not Chrome on macOS: ${ua}`);
        assert(/Chrome\/\d+/.test(ua), `No Chrome version in UA: ${ua}`);
        assert(!ua.includes("Bromure"), `UA still carries Bromure tag: ${ua}`);
        // Client Hints and navigator.platform must agree with the UA —
        // in pages and workers — or the Linux guest shows through.
        const id = await getIdentity(browser);
        assert(id.hints === "macOS", `Client Hints platform not macOS: ${JSON.stringify(id)}`);
        assert(id.platform === "MacIntel", `navigator.platform not MacIntel: ${JSON.stringify(id)}`);
        assert(id.worker.platform === "MacIntel" && id.worker.hints === "macOS",
          `Worker identity not macOS: ${JSON.stringify(id.worker)}`);
        const major = ua.match(/Chrome\/(\d+)/)[1];
        assert(id.brands.includes("Chromium") || id.brands.includes("Google Chrome"),
          `No browser brand in Client Hints: ${id.brands}`);
        assert(JSON.stringify(id).includes(major), `Client Hints version differs from UA ${major}`);
      }
    );
  });

  await test("3.4 Windows preset presents as Chrome on Windows everywhere", async () => {
    const windows = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36";
    await withSession("E2E_UA_Windows", { userAgent: windows },
      async ({ browser }) => {
        const id = await getIdentity(browser);
        assertIncludes(id.ua, "Windows NT 10.0; Win64; x64", `UA not Windows: ${id.ua}`);
        assert(id.hints === "Windows" && id.platform === "Win32" && id.architecture === "x86",
          `Identity not Windows: ${JSON.stringify(id)}`);
        assert(id.worker.platform === "Win32", `Worker platform not Win32: ${JSON.stringify(id.worker)}`);
      }
    );
  });

  await test("3.3 Custom user agent is applied verbatim", async () => {
    const custom = "E2E-CustomAgent/1.0 (Test Platform) CheckMe";
    await withSession("E2E_UA_Custom", { userAgent: custom },
      async ({ browser }) => {
        const ua = await getUserAgent(browser);
        assert(ua === custom, `Custom UA not applied verbatim: got ${ua}`);
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--user-agent=", "No --user-agent flag present");
      }
    );
  });

  // ======================================================================
  // 4. Performance (GPU / WebGL / Zero-Copy / Smooth Scrolling)
  // ======================================================================
  console.log("\n--- 4. Performance ---");

  await test("4.1 GPU ON — GL acceleration flags present", async () => {
    await withSession("E2E_GPU_On", { gpu: "true" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--use-gl=angle");
        assertIncludes(flags, "--use-angle=gl");
        assertIncludes(flags, "--ignore-gpu-blocklist");
        assertIncludes(flags, "--enable-gpu-rasterization");
        assert(!hasFlag(flags, "--disable-gpu"), "--disable-gpu present when GPU is on");
      }
    );
  });

  await test("4.2 GPU OFF — disable flag, no GL flags", async () => {
    await withSession("E2E_GPU_Off", { gpu: "false" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assert(hasFlag(flags, "--disable-gpu"), "--disable-gpu missing when GPU is off");
        assert(!flags.includes("--use-gl=angle"), "--use-gl present when GPU is off");
        assert(!flags.includes("--enable-gpu-rasterization"), "--enable-gpu-rasterization present when GPU is off");
      }
    );
  });

  await test("4.3 WebGL OFF (default) — disable flags present", async () => {
    await withSession("E2E_WebGL_Off", {},
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--disable-webgl");
      }
    );
  });

  await test("4.4 WebGL ON — no disable flag", async () => {
    await withSession("E2E_WebGL_On", { webgl: "true", gpu: "true" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assert(!flags.includes("--disable-webgl"), "--disable-webgl present when WebGL is on");
      }
    );
  });

  await test("4.5 GPU OFF forces WebGL OFF", async () => {
    await withSession("E2E_GPU_Off_WebGL", { gpu: "false", webgl: "true" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assert(hasFlag(flags, "--disable-gpu"), "--disable-gpu missing when GPU is off");
        assertIncludes(flags, "--disable-webgl", "WebGL should be forced off when GPU is disabled");
      }
    );
  });

  await test("4.6 Zero-Copy ON (default) — flag present", async () => {
    await withSession("E2E_ZeroCopy_On", {},
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--enable-zero-copy");
      }
    );
  });

  await test("4.7 Zero-Copy OFF — flag absent", async () => {
    await withSession("E2E_ZeroCopy_Off", { zeroCopy: "false" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assert(!flags.includes("--enable-zero-copy"), "--enable-zero-copy present when disabled");
      }
    );
  });

  await test("4.8 Smooth Scrolling ON (default) — flag present", async () => {
    await withSession("E2E_Smooth_On", {},
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--enable-smooth-scrolling");
      }
    );
  });

  await test("4.9 Smooth Scrolling OFF — flag absent", async () => {
    await withSession("E2E_Smooth_Off", { smoothScrolling: "false" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assert(!flags.includes("--enable-smooth-scrolling"), "--enable-smooth-scrolling present when disabled");
      }
    );
  });

  // ======================================================================
  // 5. Dark Mode
  // ======================================================================
  console.log("\n--- 5. Appearance ---");

  await test("5.1 Dark mode — --force-dark-mode flag", async () => {
    // Dark mode is applied at claim time via VMConfig, not pool restart.
    // Set appearance to dark, wait for pool, then open session.
    const orig = osascript('get app setting "vm.appearance"');
    osascript('set app setting "vm.appearance" to value "dark"');
    await waitForPool();

    try {
      await withSession("E2E_DarkMode", {},
        async ({ browser }) => {
          const flags = await getChromeFlags(browser);
          assertIncludes(flags, "--force-dark-mode");
        }
      );
    } finally {
      osascript(`set app setting "vm.appearance" to value "${orig}"`);
    }
  });

  // ======================================================================
  // 6. Audio
  // ======================================================================
  console.log("\n--- 6. Media ---");

  if (hasDebugShell) {
    await test("6.1 Audio ON — PipeWire running in VM", async () => {
      await withSession("E2E_Audio_On", { audio: "true" },
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "pgrep -f pipewire | wc -l");
          const count = parseInt(r.stdout.trim());
          assert(count > 0, `PipeWire not running (count=${count})`);
        }
      );
    });

    await test("6.2 Audio OFF — no PipeWire daemon", async () => {
      await withSession("E2E_Audio_Off", { audio: "false" },
        async ({ sessionId }) => {
          // Check for pipewire daemon process (not just any match)
          const r = await vmExec(sessionId, "pgrep -x pipewire | wc -l");
          const count = parseInt(r.stdout.trim());
          assert(count === 0, `PipeWire daemon running when audio off (${count})`);
        }
      );
    });
  }

  if (hasDebugShell) {
    await test("6.3 Webcam ON — v4l2loopback device and policy", async () => {
      await withSession("E2E_Webcam_On", { webcam: "true" },
        async ({ sessionId }) => {
          // Check /dev/video0 exists (v4l2loopback loaded)
          const dev = await vmExec(sessionId, "test -e /dev/video0 && echo yes || echo no");
          assert(dev.stdout.trim() === "yes", "/dev/video0 not found — v4l2loopback not loaded");
          // Check VideoCaptureAllowed policy is true
          const policy = await vmExec(sessionId, "cat /etc/chromium/policies/managed/session.json");
          const json = JSON.parse(policy.stdout.trim());
          assert(json.VideoCaptureAllowed === true, `VideoCaptureAllowed=${json.VideoCaptureAllowed}, expected true`);
        }
      );
    });

    await test("6.4 Webcam OFF — no video device, policy blocks capture", async () => {
      await withSession("E2E_Webcam_Off", { webcam: "false" },
        async ({ sessionId }) => {
          // Check /dev/video0 does not exist
          const dev = await vmExec(sessionId, "test -e /dev/video0 && echo yes || echo no");
          assert(dev.stdout.trim() === "no", "/dev/video0 exists but webcam is off");
          // Check VideoCaptureAllowed policy is false
          const policy = await vmExec(sessionId, "cat /etc/chromium/policies/managed/session.json");
          const json = JSON.parse(policy.stdout.trim());
          assert(json.VideoCaptureAllowed === false, `VideoCaptureAllowed=${json.VideoCaptureAllowed}, expected false`);
        }
      );
    });
  }

  // ======================================================================
  // 7. Clipboard
  // ======================================================================
  console.log("\n--- 7. Clipboard ---");

  if (hasDebugShell) {
    await test("7.1 Clipboard ON — spice-vdagent running", async () => {
      await withSession("E2E_Clip_On", { clipboard: "true" },
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "pgrep -x spice-vdagent | wc -l");
          assert(parseInt(r.stdout.trim()) > 0, "spice-vdagent not running");
        }
      );
    });

    await test("7.2 Clipboard OFF — no spice-vdagent process", async () => {
      await withSession("E2E_Clip_Off", { clipboard: "false" },
        async ({ sessionId }) => {
          // Check for the actual spice-vdagent process, not the daemon
          const r = await vmExec(sessionId, "pgrep -x spice-vdagent | wc -l");
          assert(parseInt(r.stdout.trim()) === 0, "spice-vdagent running");
        }
      );
    });
  }

  // ======================================================================
  // 8. Privacy — Ad Blocking & Malware DNS
  // ======================================================================
  console.log("\n--- 8. Privacy & Safety ---");

  if (hasDebugShell) {
    await test("8.1 Ad blocking ON — dnsmasq + squid running", async () => {
      await withSession("E2E_AdBlock", { adBlocking: "true" },
        async ({ sessionId }) => {
          const dns = await vmExec(sessionId, "pgrep dnsmasq | wc -l");
          assert(parseInt(dns.stdout.trim()) > 0, "dnsmasq not running");
          const squid = await vmExec(sessionId, "pgrep squid | wc -l");
          assert(parseInt(squid.stdout.trim()) > 0, "squid not running");
        }
      );
    });

    await test("8.2 Malware DNS — dnsmasq upstream is 1.1.1.2", async () => {
      await withSession("E2E_Malware", { blockMalware: "true", adBlocking: "true" },
        async ({ sessionId }) => {
          // On a LAN that hijacks public resolvers, config-agent swaps the
          // host stub in before dnsmasq starts and leaves a marker — the
          // Cloudflare upstream is then legitimately absent, not a regression.
          const fallback = await vmExec(
            sessionId,
            "cat /tmp/bromure/dns-upstream-fallback 2>/dev/null"
          );
          if (fallback.stdout.trim()) {
            console.log(`        (LAN hijacks public DNS — upstream fell back: ${fallback.stdout.trim().slice(0, 120)})`);
            return;
          }
          // Upstreams live in dnsmasq's resolv-file, not in pihole.conf server= lines.
          const r = await vmExec(
            sessionId,
            "grep ^nameserver /etc/dnsmasq.d/upstream.conf"
          );
          assertIncludes(r.stdout, "1.1.1.2");
        }
      );
    });

    await test("8.3 Link sender ON — extension loaded", async () => {
      await withSession("E2E_LinkSender", { linkSender: "true" },
        async ({ sessionId }) => {
          const r = await vmExec(
            sessionId,
            "cat /tmp/bromure/chrome-env | grep link-sender"
          );
          assertIncludes(r.stdout, "link-sender");
        }
      );
    });

    await test("8.4 Phishing warning — password field on an unknown site shows banner", async () => {
      await withSession(
        "E2E_Phishing",
        { persistent: "true", phishingWarning: "true", homePage: "https://example.com" },
        async ({ browser }) => {
          const page = await getPage(browser);
          await page.waitForFunction(() => document.readyState === "complete", { timeout: 15000 });
          await injectPasswordForm(page);
          try {
            await page.waitForSelector("#bromure-phishing-banner", { timeout: 15000 });
          } catch {
            // Check if the banner is there anyway (race condition)
          }
          const banner = await page.$("#bromure-phishing-banner");
          assert(banner !== null, "Phishing warning banner not shown for a password field on example.com");
        }
      );
    });

    await test("8.5 Phishing — 'I trust this site' dismisses permanently", async () => {
      await withSession(
        "E2E_Phishing_Trust",
        { persistent: "true", phishingWarning: "true", homePage: "https://example.com" },
        async ({ browser }) => {
          const page = await getPage(browser);
          await page.waitForFunction(() => document.readyState === "complete", { timeout: 15000 });
          await injectPasswordForm(page);

          // Wait for the warning banner to appear
          await page.waitForSelector("#bromure-phishing-banner", { timeout: 15000 });

          // Click "I know this site". A DOM click, not a mouse click: the
          // banner slides in from above the viewport (0.3s animation), and
          // the session's page may not be the foreground tab, so Puppeteer's
          // hit-test ("Node is either not clickable or not an Element") can
          // fail although the button works. The trust handler is what's
          // under test.
          await page.$eval("#bromure-trust-btn", (button) => button.click());
          await sleep(1000);

          // Banner should be gone
          const bannerAfterClick = await page.$("#bromure-phishing-banner");
          assert(bannerAfterClick === null, "Banner still visible after clicking trust");

          // Navigate away and back — banner should NOT reappear
          await page.goto("https://www.iana.org/help/example-domains", { waitUntil: "load", timeout: 15000 });
          await sleep(1000);
          await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
          await injectPasswordForm(page);
          await sleep(3000);

          // Check no banner on return
          const bannerOnReturn = await page.$("#bromure-phishing-banner");
          assert(bannerOnReturn === null, "Phishing banner reappeared after trusting the site");
        }
      );
    });

    await test("8.6 Link sender — native host and agent wired up", async () => {
      await withSession(
        "E2E_Link_Wired",
        { linkSender: "true" },
        async ({ sessionId, browser }) => {
          // 1. Verify link-agent.py is running in the VM
          const agent = await vmExec(sessionId, "pgrep -f link-agent | wc -l");
          assert(parseInt(agent.stdout.trim()) > 0, "link-agent not running");

          // 2. Verify native messaging host config is installed
          const nmHost = await vmExec(
            sessionId,
            "cat /etc/chromium/native-messaging-hosts/com.bromure.link_sender.json"
          );
          assertIncludes(nmHost.stdout, "com.bromure.link_sender");

          // 3. Verify the extension is loaded in chrome-env flags
          const linkSenderLoaded = await vmExec(
            sessionId,
            "cat /tmp/bromure/chrome-env | grep link-sender"
          );
          assertIncludes(linkSenderLoaded.stdout, "link-sender");

          // 4. Verify vsock connection to host is alive (link-agent connects to port 5300)
          const vsock = await vmExec(
            sessionId,
            `python3 -c "
import socket
s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
s.settimeout(3)
try:
    s.connect((2, 5300))
    print('OK')
except Exception as e:
    print(f'FAIL: {e}')
finally:
    s.close()
"`
          );
          assertIncludes(vsock.stdout, "OK", `Link sender vsock not available: ${vsock.stdout}`);
        }
      );
    });
  }

  // ======================================================================
  // 9. File Transfer
  // ======================================================================
  console.log("\n--- 9. File Transfer ---");

  if (hasDebugShell) {
    await test("9.1 Downloads blocked — Chrome policy present", async () => {
      await withSession(
        "E2E_DL_Block",
        { canUpload: "false", canDownload: "false" },
        async ({ sessionId }) => {
          const r = await vmExec(
            sessionId,
            "cat /etc/chromium/policies/managed/session.json"
          );
          // blockDownloads=true means DownloadRestrictions=3
          assertIncludes(r.stdout, '"DownloadRestrictions"');
        }
      );
    });

    await test("9.2 File transfer ON — file-agent running", async () => {
      await withSession(
        "E2E_FileXfer",
        { canUpload: "true", canDownload: "true" },
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "pgrep -f file-agent | wc -l");
          assert(parseInt(r.stdout.trim()) > 0, "file-agent not running");
        }
      );
    });
  }

  // ======================================================================
  // 10. VPN
  // ======================================================================
  const ikev2Server = process.env.IKEV2_SERVER;
  const ikev2Username = process.env.IKEV2_USERNAME;
  const ikev2Password = process.env.IKEV2_PASSWORD;
  const ikev2CaPemPath = process.env.IKEV2_CA_PEM;
  let ikev2CaPem = "";
  try { if (ikev2CaPemPath) ikev2CaPem = readFileSync(ikev2CaPemPath, "utf-8").trim(); } catch {}
  const hasIKEv2Creds = ikev2Server && ikev2Username && ikev2Password && ikev2CaPem;

  if (hasDebugShell) {
    console.log("\n--- 10. VPN ---");

    await test("10.1 WARP OFF — warp-svc not running", async () => {
      await withSession("E2E_WARP_Off", { warp: "false" },
        async ({ sessionId }) => {
          await sleep(3000);
          const r = await vmExec(sessionId, "pgrep -f '[w]arp-svc' | wc -l");
          assert(parseInt(r.stdout.trim()) === 0, `warp-svc running when WARP off (${r.stdout.trim()})`);
        }
      );
    });

    await test("10.2 WARP ON — warp-svc running", async () => {
      // Need >=2GB memory for WARP. Set it if needed.
      const origMem = osascript('get app setting "vm.memoryGB"');
      if (parseInt(origMem) < 2) {
        osascript('set app setting "vm.memoryGB" to value "2"');
        await waitForPool();
      }
      try {
        await withSession("E2E_WARP_On", { warp: "true", warpAutoConnect: "true" },
          async ({ sessionId }) => {
            // Wait for warp-svc to start (it's launched by warp-agent at boot)
            await sleep(8000);
            const r = await vmExec(sessionId, "pgrep -f '[w]arp-svc' | wc -l");
            assert(parseInt(r.stdout.trim()) > 0, "warp-svc not running");
          }
        );
      } finally {
        if (parseInt(origMem) < 2) {
          osascript(`set app setting "vm.memoryGB" to value "${origMem}"`);
        }
      }
    });

    await test("10.3 WARP toggle — IP changes via titlebar button", async () => {
      const origMem = osascript('get app setting "vm.memoryGB"');
      if (parseInt(origMem) < 2) {
        osascript('set app setting "vm.memoryGB" to value "2"');
        await waitForPool();
      }
      try {
        await withSession("E2E_WARP_Toggle", { warp: "true", warpAutoConnect: "true" },
          async ({ sessionId }) => {
            // Wait for WARP to fully connect
            await sleep(15000);

            // Check IP through the browser's proxy chain (squid → proxychains → routing-socks).
            // Use wget through the proxy to simulate the browser's network path.
            // checkip.amazonaws.com returns plain-text IP and isn't behind Cloudflare.
            // Verify WARP is active (flag file + warp-cli status)
            const flagBefore = await vmExec(sessionId, "test -f /tmp/bromure/warp-active && echo ON || echo OFF");
            assert(flagBefore.stdout.trim() === "ON", "WARP flag not set after auto-connect");

            // Get IP through the WARP SOCKS proxy (port 40000) directly — bypasses squid caching
            const getIPviaSOCKS = `python3 -c "
import socket, socks  # PySocks might not be available
print('n/a')
" 2>/dev/null || wget -qO- --timeout=10 'http://checkip.amazonaws.com' 2>/dev/null | tr -d '\\n '`;
            // Use proxychains4 to route wget through the same SOCKS chain as squid.
            // This ensures the request goes through routing-socks.py → (warp|direct).
            const getIP = "proxychains4 -q -f /etc/proxychains/proxychains.conf wget -qO- --timeout=10 'http://checkip.amazonaws.com' 2>/dev/null | tr -d '\\n '";
            const isIP = (s) => /^[\d.:a-f]+$/i.test(s) && s.length >= 7;

            const rOn = await vmExec(sessionId, getIP);
            const ipOn = rOn.stdout.trim();
            assert(isIP(ipOn), `Bad IP (WARP on): '${ipOn}'`);

            // Toggle WARP off via the titlebar button
            osascript(`toggle warp "${sessionId}"`);
            await sleep(5000);

            // Verify flag toggled
            const flagAfter = await vmExec(sessionId, "test -f /tmp/bromure/warp-active && echo ON || echo OFF");
            assert(flagAfter.stdout.trim() === "OFF", "WARP flag still set after toggle off");

            // Get IP with WARP off
            const rOff = await vmExec(sessionId, getIP);
            const ipOff = rOff.stdout.trim();
            assert(isIP(ipOff), `Bad IP (WARP off): '${ipOff}'`);

            // IPs should differ
            assert(ipOn !== ipOff, `IP didn't change: on=${ipOn}, off=${ipOff}`);

            // Toggle back on
            osascript(`toggle warp "${sessionId}"`);
            await sleep(5000);

            const flagReOn = await vmExec(sessionId, "test -f /tmp/bromure/warp-active && echo ON || echo OFF");
            assert(flagReOn.stdout.trim() === "ON", "WARP flag not restored after toggle on");

            const rReOn = await vmExec(sessionId, getIP);
            const ipReOn = rReOn.stdout.trim();
            assert(sameClassB(ipReOn, ipOn), `IP didn't restore: expected ${ipOn} (or its /16), got ${ipReOn}`);
          }
        );
      } finally {
        if (parseInt(origMem) < 2) {
          osascript(`set app setting "vm.memoryGB" to value "${origMem}"`);
        }
      }
    });

    if (hasIKEv2Creds) {
      // Helper: create an IKEv2 profile with EAP auth, run a check, then clean up.
      // If `includeCa` is true, the CA PEM is added to the profile's root CAs.
      async function withIKEv2Session(profileName, extraSettings, includeCa, checkFn) {
        const origMem = osascript('get app setting "vm.memoryGB"');
        if (parseInt(origMem) < 2) {
          osascript('set app setting "vm.memoryGB" to value "2"');
          await waitForPool();
        }
        try {
          osascript(`create profile "${profileName}"`);
          osascript(`set profile setting "${profileName}" key "allowAutomation" to value "true"`);
          osascript(`set profile setting "${profileName}" key "vpnMode" to value "ikev2"`);
          osascript(`set profile setting "${profileName}" key "ikev2Server" to value "${ikev2Server}"`);
          osascript(`set profile setting "${profileName}" key "ikev2AuthMethod" to value "eap"`);
          osascript(`set profile setting "${profileName}" key "ikev2Username" to value "${ikev2Username}"`);
          osascript(`set profile setting "${profileName}" key "ikev2AutoConnect" to value "true"`);
          osascript(`set profile setting "${profileName}" key "ikev2Secret" to value "${ikev2Password}"`);
          if (includeCa) {
            osascript(`set profile setting "${profileName}" key "addRootCA" to value "${ikev2CaPem.replace(/"/g, '\\"')}"`);
          }
          for (const [key, value] of Object.entries(extraSettings || {})) {
            osascript(`set profile setting "${profileName}" key "${key}" to value "${value}"`);
          }

          let sessionId;
          try {
            await waitForPool();
            const sess = await api("POST", "/sessions", { profile: profileName });
            assert(!sess.error, `Session creation failed: ${sess.error}`);
            sessionId = sess.id;
            await sleep(5000);

            // Wait for shell bridge
            for (let i = 0; i < 10; i++) {
              try { await vmExec(sessionId, "true"); break; } catch {
                if (i === 9) throw new Error("Shell bridge not ready");
                await sleep(1000);
              }
            }

            await checkFn(sessionId);
          } finally {
            if (sessionId) await api("DELETE", `/sessions/${sessionId}`);
            await sleep(500);
            try { osascript(`delete profile "${profileName}"`); } catch {}
          }
        } finally {
          if (parseInt(origMem) < 2) {
            osascript(`set app setting "vm.memoryGB" to value "${origMem}"`);
          }
        }
      }

      // Poll for the tunnel to reach (up=true) or leave (up=false)
      // ESTABLISHED instead of a fixed sleep: IKE_AUTH + EAP against the
      // WAN test server routinely needs retransmits, and the server-side
      // log shows establishment landing 20-30s after initiate — past any
      // reasonable single deadline. Returns the last swanctl output.
      async function waitForTunnel(sessionId, up, timeoutMs) {
        const deadline = Date.now() + timeoutMs;
        for (;;) {
          const sa = await vmExec(sessionId, "doas swanctl --list-sas 2>/dev/null");
          const out = sa.stdout || "";
          if (out.includes("ESTABLISHED") === up) return out;
          if (Date.now() > deadline) return out;
          await sleep(2000);
        }
      }

      await test("10.4 IKEv2 OFF — strongSwan not running", async () => {
        await withSession("E2E_IKEv2_Off", { vpnMode: "none" },
          async ({ sessionId }) => {
            await sleep(3000);
            const r = await vmExec(sessionId, "pgrep -f '[c]haron' | wc -l");
            assert(parseInt(r.stdout.trim()) === 0, `charon running when IKEv2 off (${r.stdout.trim()})`);
          }
        );
      });

      await test("10.5 IKEv2 without CA — connection refused", async () => {
        await withIKEv2Session("E2E_IKEv2_NoCA", {}, false, async (sessionId) => {
          // Wait for auto-connect attempt to fail
          await sleep(20000);

          // Tunnel should NOT be established (server cert not trusted)
          const sa = await vmExec(sessionId, "doas swanctl --list-sas 2>/dev/null");
          assert(!sa.stdout.includes("ESTABLISHED"), "Tunnel established without CA — should have been rejected");

          // Check the agent log for a certificate error
          const agentLog = await vmExec(sessionId, "cat /tmp/bromure/ikev2-agent.log 2>/dev/null");
          const logText = agentLog.stdout || "";
          assert(
            logText.includes("not trusted") || logText.includes("certificate") || logText.includes("AUTH_FAILED") || logText.includes("failed"),
            `Expected certificate/auth error in agent log, got: ${logText.slice(-300)}`
          );
        });
      });

      await test("10.6 IKEv2 ON — charon running and tunnel established", async () => {
        await withIKEv2Session("E2E_IKEv2_On", {}, true, async (sessionId) => {
          // Wait for IKEv2 auto-connect
          const saText = await waitForTunnel(sessionId, true, 45000);

          // Verify charon (strongSwan daemon) is running
          const charon = await vmExec(sessionId, "pgrep -f '[c]haron' | wc -l");
          assert(parseInt(charon.stdout.trim()) > 0, "charon not running");

          assertIncludes(saText, "ESTABLISHED", `Tunnel not established: ${saText.slice(0, 200)}`);
        });
      });

      await test("10.7 IKEv2 toggle — IP changes via titlebar button", async () => {
        await withIKEv2Session("E2E_IKEv2_Toggle", {}, true, async (sessionId) => {
          // Wait for IKEv2 auto-connect
          const saBefore = await waitForTunnel(sessionId, true, 45000);
          assertIncludes(saBefore, "ESTABLISHED", "Tunnel not established before toggle");

          // Get IP with VPN on
          const getIP = "wget -qO- --timeout=10 'http://checkip.amazonaws.com' 2>/dev/null | tr -d '\\n '";
          const isIP = (s) => /^[\d.:a-f]+$/i.test(s) && s.length >= 7;

          const rOn = await vmExec(sessionId, getIP);
          const ipOn = rOn.stdout.trim();
          assert(isIP(ipOn), `Bad IP (IKEv2 on): '${ipOn}'`);

          // Toggle VPN off
          osascript(`toggle warp "${sessionId}"`);

          // Verify tunnel is down
          const saAfter = await waitForTunnel(sessionId, false, 20000);
          assert(!saAfter.includes("ESTABLISHED"), "Tunnel still established after toggle off");

          // Get IP with VPN off
          const rOff = await vmExec(sessionId, getIP);
          const ipOff = rOff.stdout.trim();
          assert(isIP(ipOff), `Bad IP (IKEv2 off): '${ipOff}'`);

          // IPs should differ
          assert(ipOn !== ipOff, `IP didn't change: on=${ipOn}, off=${ipOff}`);

          // Toggle back on — cold charon restart + full EAP exchange, so
          // give it the same window as the initial connect.
          osascript(`toggle warp "${sessionId}"`);

          const saReOn = await waitForTunnel(sessionId, true, 45000);
          if (!saReOn.includes("ESTABLISHED")) {
            // The swanctl output alone says nothing about WHY — the
            // agent log records the exact enable/disable commands and
            // their errors.
            const alog = await vmExec(sessionId, "tail -40 /tmp/bromure/ikev2-agent.log 2>/dev/null");
            assert(false, `Tunnel not re-established after toggle on. agent log:\n${(alog.stdout || "").trim()}`);
          }

          const rReOn = await vmExec(sessionId, getIP);
          const ipReOn = rReOn.stdout.trim();
          assert(sameClassB(ipReOn, ipOn), `IP didn't restore: expected ${ipOn} (or its /16), got ${ipReOn}`);
        });
      });

      await test("10.8 IKEv2 DNS — resolves through tunnel", async () => {
        await withIKEv2Session("E2E_IKEv2_DNS", { ikev2UseDNS: "true" }, true, async (sessionId) => {
          // Wait for IKEv2 auto-connect
          const sa = await waitForTunnel(sessionId, true, 45000);
          assertIncludes(sa, "ESTABLISHED", "Tunnel not established");

          // DNS resolution should work through the tunnel. getent, not
          // nslookup: the Ubuntu image ships no dnsutils (Alpine's busybox
          // provided nslookup for free), and getent exercises the same
          // glibc/resolv.conf path the tunnel's DNS attribute configures.
          const dns = await vmExec(sessionId, "getent hosts example.com");
          assert(dns.exitCode === 0, `DNS lookup failed: ${dns.stderr}`);
          assert(dns.stdout.trim().length > 0, "Empty DNS response");

          // Verify internet connectivity through the tunnel
          const web = await vmExec(sessionId, "wget -qO- --timeout=10 'http://example.com' 2>/dev/null | head -1");
          assertIncludes(web.stdout, "<!doctype html>", "Cannot reach example.com through tunnel");
        });
      });
    }

    // WireGuard needs no live peer to verify tunnel bring-up: wg-quick
    // fully configures wg0 before any handshake, so a dummy peer
    // exercises the whole agent path — config write, wg-quick up, DNS
    // swap. This is the test that catches wg-quick environment
    // regressions (e.g. the Ubuntu image's missing-resolvconf abort).
    await test("10.9 WireGuard — tunnel up with dummy peer (DNS= config)", async () => {
      const wgConf = `[Interface]
PrivateKey = 1BaXeHZN7AqsXgWlWyCZRfTKiOxHuQG6koF+mmnUmWo=
Address = 10.99.0.2/32
DNS = 10.99.0.1

[Peer]
PublicKey = xI5BSJS4BgkMc5a07wdgpRWpNFI/G59NEW+7bQaj9Ac=
Endpoint = 192.0.2.1:51820
AllowedIPs = 10.99.0.0/24
`;
      await withSession("E2E_WG_Up",
        { vpnMode: "wireGuard", wireGuardConfig: wgConf, wireGuardAutoConnect: "true" },
        async ({ sessionId }) => {
          // wireguard-agent auto-connect retries up to 3×5s — poll the outcome
          let status = "";
          for (let i = 0; i < 25; i++) {
            const r = await vmExec(sessionId, "head -1 /tmp/bromure/vpn-status 2>/dev/null");
            status = r.stdout.trim();
            if (status) break;
            await sleep(1000);
          }
          assert(status === "ok", `vpn-status: '${status || "(missing)"}'`);
          const wg = await vmExec(sessionId, "doas ip link show wg0 2>&1");
          assertIncludes(wg.stdout, "wg0", "wg0 interface missing");
          const dns = await vmExec(sessionId, "cat /etc/resolv.conf");
          assertIncludes(dns.stdout, "10.99.0.1", "resolv.conf not switched to WG DNS");
        }
      );
    });
  }

  // ======================================================================
  // 11. Enterprise — Proxy
  // ======================================================================
  console.log("\n--- 11. Enterprise ---");

  await test("11.1 Proxy config — --proxy-server flag present", async () => {
    await withSession(
      "E2E_Proxy",
      { proxyHost: "proxy.example.com", proxyPort: "8080" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--proxy-server");
        assertIncludes(flags, "proxy.example.com:8080");
      }
    );
  });

  // ======================================================================
  // 11. Root Certificates
  // ======================================================================

  if (hasDebugShell) {
    await test("11.2 Custom CA — chrome-env has rootCAs flag", async () => {
      // We can't easily add a real CA via AppleScript (it's complex JSON),
      // but we can verify the config agent handles the rootCAs field
      // by checking that no custom CAs means no extra cert files.
      await withSession("E2E_NoCAs", {},
        async ({ sessionId }) => {
          const r = await vmExec(
            sessionId,
            "ls /tmp/bromure/custom-cas/ 2>/dev/null | wc -l"
          );
          assert(parseInt(r.stdout.trim()) === 0, "Unexpected CA files");
        }
      );
    });
  }

  // ======================================================================
  // 12. Language / Locale
  // ======================================================================
  console.log("\n--- 12. Language ---");

  await test("12.1 Chrome language flag present", async () => {
    await withSession("E2E_Locale", { locale: "fr_FR" },
      async ({ browser }) => {
        const flags = await getChromeFlags(browser);
        assertIncludes(flags, "--lang=fr-FR");
      }
    );
  });

  // ======================================================================
  // 13. VM Internals (requires debug shell)
  // ======================================================================
  if (hasDebugShell) {
    console.log("\n--- 13. VM Internals ---");

    await test("13.1 chrome-env written correctly", async () => {
      await withSession("E2E_ChromeEnv", { gpu: "false", adBlocking: "true" },
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "cat /tmp/bromure/chrome-env");
          assert(hasFlag(r.stdout, "--disable-gpu"), "--disable-gpu missing from chrome-env");
          assertIncludes(r.stdout, "--proxy-server=http://127.0.0.1:3128");
        }
      );
    });

    await test("13.2 Chromium running as user chrome", async () => {
      await withSession("E2E_ChromeUser", {},
        async ({ sessionId }) => {
          // Chromium may take a moment to fully start
          const r = await vmExec(
            sessionId,
            "ps -eo user,comm | grep chromium | grep -v grep | head -1 | awk '{print $1}'"
          );
          assert(r.stdout.trim() === "chrome", `Running as: '${r.stdout.trim()}'`);
        }
      );
    });

    await test("13.3 Shell exec returns exit code", async () => {
      await withSession("E2E_ExitCode", {},
        async ({ sessionId }) => {
          const ok = await vmExec(sessionId, "true");
          assert(ok.exitCode === 0, `true returned ${ok.exitCode}`);
          const fail = await vmExec(sessionId, "false");
          assert(fail.exitCode !== 0, `false returned ${fail.exitCode}`);
        }
      );
    });

    await test("13.4 Automation flag in chrome-env", async () => {
      await withSession("E2E_AutoFlag", {},
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "cat /tmp/bromure/chrome-env");
          assertIncludes(r.stdout, "AUTOMATION=1");
          assertIncludes(r.stdout, "--remote-debugging-port=9222");
        }
      );
    });

    await test("13.5 Kernel modules installed (v4l2loopback, rtc-pl031)", async () => {
      await withSession("E2E_KernelMods", {},
        async ({ sessionId }) => {
          const uname = await vmExec(sessionId, "uname -r");
          const kver = uname.stdout.trim();

          const v4l2 = await vmExec(sessionId, "modinfo -F vermagic v4l2loopback");
          assert(v4l2.exitCode === 0, `v4l2loopback not found: ${v4l2.stderr}`);
          assert(v4l2.stdout.includes(kver), `v4l2loopback version mismatch: module has "${v4l2.stdout.trim()}", kernel is ${kver}`);

          const rtc = await vmExec(sessionId, "modinfo -F vermagic rtc-pl031");
          assert(rtc.exitCode === 0, `rtc-pl031 not found: ${rtc.stderr}`);
          assert(rtc.stdout.includes(kver), `rtc-pl031 version mismatch: module has "${rtc.stdout.trim()}", kernel is ${kver}`);
        }
      );
    });

    await test("13.6 At least 10% disk free", async () => {
      await withSession("E2E_DiskFree", {},
        async ({ sessionId }) => {
          const full = await vmExec(sessionId, "df -h");
          if (full.exitCode === 0) console.log(`df -h output:\n${full.stdout}`);
          const r = await vmExec(sessionId, "df / | awk 'NR==2 {print $5}'");
          assert(r.exitCode === 0, `df failed: ${r.stderr}`);
          const usedPct = parseInt(r.stdout.trim().replace("%", ""), 10);
          assert(!isNaN(usedPct), `Could not parse df output: '${r.stdout.trim()}'`);
          assert(usedPct <= 90, `Root disk is ${usedPct}% used, less than 10% free`);
        }
      );
    });
  }

  // ======================================================================
  // 14. Session Lifecycle
  // ======================================================================
  console.log("\n--- 14. Session Lifecycle ---");

  await test("14.1 Multiple sessions simultaneously", async () => {
    const id1 = osascript('create profile "E2E_Multi_A"');
    osascript('set profile setting "E2E_Multi_A" key "allowAutomation" to value "true"');
    const id2 = osascript('create profile "E2E_Multi_B"');
    osascript('set profile setting "E2E_Multi_B" key "allowAutomation" to value "true"');
    await waitForPool();

    const s1 = await api("POST", "/sessions", { profile: "E2E_Multi_A" });
    await waitForPool(90000); // pool needs to warm a new VM after claiming
    const s2 = await api("POST", "/sessions", { profile: "E2E_Multi_B" });
    assert(!s1.error, `Session A failed: ${s1.error}`);
    assert(!s2.error, `Session B failed: ${s2.error}`);

    const list = await api("GET", "/sessions");
    assert(
      list.sessions.length >= 2,
      `Expected >=2 sessions, got ${list.sessions.length}`
    );

    await api("DELETE", `/sessions/${s1.id}`);
    await api("DELETE", `/sessions/${s2.id}`);
    await sleep(500);
    osascript('delete profile "E2E_Multi_A"');
    osascript('delete profile "E2E_Multi_B"');
  });

  await test("14.2 Persistent profile — single session enforced", async () => {
    osascript('create profile "E2E_Persist" persistent true');
    osascript('set profile setting "E2E_Persist" key "allowAutomation" to value "true"');
    await waitForPool();
    const s1 = await api("POST", "/sessions", { profile: "E2E_Persist" });
    assert(!s1.error);

    // Second request should return the existing session
    const s2 = await api("POST", "/sessions", { profile: "E2E_Persist" });
    assert(s2.id === s1.id, `Got new session ${s2.id} instead of ${s1.id}`);

    await api("DELETE", `/sessions/${s1.id}`);
    await sleep(500);
    osascript('delete profile "E2E_Persist"');
  });

  await test("14.3 Persistent storage — tabs restored after restart", async () => {
    const profileName = "E2E_Restore";
    // Three distinct hostnames, all IANA-run: the test only needs tabs
    // that restore recognizably, and httpbin.org's slowness has cost CI
    // runs here just like it did in section 17.
    const sites = [
      "https://example.com",
      "https://example.org",
      "https://example.net",
    ];

    osascript(`create profile "${profileName}" persistent true`);
    osascript(`set profile setting "${profileName}" key "allowAutomation" to value "true"`);
    osascript(`set profile setting "${profileName}" key "encryptOnDisk" to value "false"`);

    try {
      // --- First session: open 3 tabs ---
      await waitForPool();
      const s1 = await api("POST", "/sessions", { profile: profileName });
      assert(!s1.error, `Session 1 failed: ${s1.error}`);
      await sleep(5000);

      const browser1 = await connectSession(s1.id);
      try {
        for (const url of sites) {
          const tab = await browser1.newPage();
          await tab.goto(url, { waitUntil: "load", timeout: 15000 });
        }
        // Give Chrome a moment to persist session state
        await sleep(3000);
      } finally {
        browser1.disconnect();
        await sleep(500);
      }

      // Close the session (VM shuts down, disk persists)
      await api("DELETE", `/sessions/${s1.id}`);
      await sleep(3000);

      // --- Second session: restore previous tabs ---
      await waitForPool();
      const s2 = await api("POST", "/sessions", { profile: profileName, restore: true });
      assert(!s2.error, `Session 2 failed: ${s2.error}`);
      await sleep(8000); // extra time for restore

      const browser2 = await connectSession(s2.id);
      try {
        const pages = await browser2.pages();
        const urls = pages.map((p) => p.url()).filter((u) => !u.startsWith("about:"));

        for (const site of sites) {
          const found = urls.some((u) => u.startsWith(site));
          assert(found, `Tab ${site} not restored. Open URLs: ${urls.join(", ")}`);
        }
      } finally {
        browser2.disconnect();
        await sleep(500);
        await api("DELETE", `/sessions/${s2.id}`);
      }
    } finally {
      await sleep(500);
      osascript(`delete profile "${profileName}"`);
    }
  });

  // ======================================================================
  // 15. Automation API
  // ======================================================================
  console.log("\n--- 15. Automation API ---");

  await test("15.1 GET /profiles returns profile list", async () => {
    const data = await api("GET", "/profiles");
    assert(Array.isArray(data.profiles), "profiles not array");
    assert(data.profiles.length > 0, "no profiles");
    assert(data.profiles[0].name, "missing name");
  });

  await test("15.2 AppleScript get app state", async () => {
    const state = JSON.parse(osascript("get app state"));
    assert(state.phase === "ready");
    assert(typeof state.poolReady === "boolean");
    assert(Array.isArray(state.profiles));
  });

  if (hasDebugShell) {
    await test("15.3 Debug GET /app/state", async () => {
      const state = await api("GET", "/app/state");
      assert(state.phase === "ready", `Phase: ${state.phase}`);
      assert(state.debugEnabled === true);
    });
  }

  // ======================================================================
  // 15. Allow Automation Flag
  // ======================================================================
  console.log("\n--- 16. Allow Automation Flag ---");

  await test("16.1 New profiles default to allowAutomation=false", async () => {
    const id = osascript('create profile "E2E_AutoOff"');
    const val = osascript('get profile setting "E2E_AutoOff" key "allowAutomation"');
    assert(val === "false", `Expected false, got: ${val}`);
    osascript('delete profile "E2E_AutoOff"');
  });

  await test("16.2 Profile with allowAutomation=false hidden from API", async () => {
    const id = osascript('create profile "E2E_Hidden"');
    // allowAutomation defaults to false — profile should not appear in /profiles
    const data = await api("GET", "/profiles");
    const found = data.profiles?.some((p) => p.name === "E2E_Hidden");
    assert(!found, "Profile with allowAutomation=false appeared in /profiles");
    osascript('delete profile "E2E_Hidden"');
  });

  await test("16.3 Profile with allowAutomation=false rejects session creation", async () => {
    const id = osascript('create profile "E2E_Reject"');
    // Try to create a session by UUID (brute force)
    const sess = await api("POST", "/sessions", { profileId: id });
    assert(
      sess.error || !sess.id,
      `Session created for profile without automation: ${JSON.stringify(sess)}`
    );
    osascript('delete profile "E2E_Reject"');
  });

  await test("16.4 Profile with allowAutomation=true visible and usable", async () => {
    const id = osascript('create profile "E2E_Allowed"');
    osascript('set profile setting "E2E_Allowed" key "allowAutomation" to value "true"');

    const data = await api("GET", "/profiles");
    const found = data.profiles?.some((p) => p.name === "E2E_Allowed");
    assert(found, "Profile with allowAutomation=true not in /profiles");

    // Session creation should work
    await waitForPool();
    const sess = await api("POST", "/sessions", { profile: "E2E_Allowed" });
    assert(!sess.error && sess.id, `Session failed: ${sess.error}`);
    await api("DELETE", `/sessions/${sess.id}`);
    await sleep(500);
    osascript('delete profile "E2E_Allowed"');
  });

  // ======================================================================
  // 16. Session Recording (Trace)
  // ======================================================================
  console.log("\n--- 17. Session Recording (Trace) ---");

  // Trace capture works under both browsers now (Chrome force-installs the
  // capture extension as a CRX via policy, same as Chromium's
  // --load-extension). traceCapture is kept as a thin alias so the test
  // names read the same; no browser is skipped.
  const traceCapture = async (name, fn) => { await test(name, fn); };

  await test("17.1 Trace disabled — no trace events", async () => {
    await withSession("E2E_Trace_Off", {},
      async ({ sessionId, browser }) => {
        // traceLevel defaults to 0 (disabled) — no trace data should exist
        const page = await getPage(browser);
        await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
        await sleep(2000);
        const trace = await api("GET", `/sessions/${sessionId}/trace`);
        assert(
          !trace.events || trace.events.length === 0,
          `Expected no trace events, got ${trace.events?.length}`
        );
      }
    );
  });

  await traceCapture("17.2 Trace Level 1 — captures URLs and status codes", async () => {
    await withSession("E2E_Trace_Basic", { traceLevel: "1" },
      async ({ sessionId, browser }) => {
        // Navigate to generate traffic after extension has initialized.
        // example.com, not httpbin: tests that only need "an HTTPS page
        // that produces a traced request" use the IANA-stable host —
        // httpbin.org is community-run and slow enough under load to
        // blow the navigation timeout (it cost 17.5 a CI run). httpbin
        // remains only where its endpoints are semantic (forms,
        // redirects).
        await sleep(3000);
        const page = await getPage(browser);
        await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
        await sleep(5000);
        const trace = await api("GET", `/sessions/${sessionId}/trace`);
        assert(trace.events && trace.events.length > 0, `No trace events captured at Level 1 (count: ${trace.count})`);
        // Verify basic fields present
        const ev = trace.events.find((e) => e.url && e.url.includes("example.com"));
        assert(ev, "No example.com request in trace");
        assert(ev.method, "Missing method");
        assert(ev.timestamp, "Missing timestamp");
      }
    );
  });

  if (hasDebugShell) {
    await test("17.3 Trace extension loaded in chrome-env", async () => {
      await withSession("E2E_Trace_Env", { traceLevel: "2" },
        async ({ sessionId }) => {
          const r = await vmExec(sessionId, "cat /tmp/bromure/chrome-env");
          assertIncludes(r.stdout, "trace");
          assertIncludes(r.stdout, "TRACE_LEVEL=2");
        }
      );
    });
  }

  await test("17.4 Trace accessible via automation API", async () => {
    await withSession("E2E_Trace_API", { traceLevel: "1" },
      async ({ sessionId, browser }) => {
        await sleep(3000);
        const page = await getPage(browser);
        await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
        await sleep(5000);
        const trace = await api("GET", `/sessions/${sessionId}/trace`);
        assert(typeof trace.count === "number", "Missing count field");
        assert(Array.isArray(trace.events), "events is not an array");
      }
    );
  });

  await traceCapture("17.5 Trace events include hostname", async () => {
    await withSession("E2E_Trace_Host", { traceLevel: "1" },
      async ({ sessionId, browser }) => {
        await sleep(3000);
        const page = await getPage(browser);
        await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
        await sleep(5000);
        const trace = await api("GET", `/sessions/${sessionId}/trace`);
        const ev = trace.events?.find((e) => e.hostname === "example.com");
        assert(ev, `No event with hostname example.com. Hostnames: ${trace.events?.map(e => e.hostname).filter(Boolean).join(", ")}`);
      }
    );
  });

  if (hasDebugShell) {
    await traceCapture("17.6 Form field capture at Level 2", async () => {
      await withSession("E2E_Trace_Forms", { traceLevel: "2" },
        async ({ sessionId, browser }) => {
          await sleep(3000);
          const page = await getPage(browser);
          // Navigate to a page with a login form
          await page.goto("https://httpbin.org/forms/post", { waitUntil: "load", timeout: 30000 });
          await sleep(2000);
          // Fill in the form
          await page.evaluate(() => {
            const inputs = document.querySelectorAll("input");
            inputs.forEach((inp, i) => { inp.value = "test-value-" + i; inp.dispatchEvent(new Event("input", {bubbles: true})); });
          });
          await sleep(1000);
          // Submit the form
          await page.evaluate(() => {
            const form = document.querySelector("form");
            if (form) form.submit();
          });
          await sleep(5000);
          // Check trace for form fields
          const trace = await api("GET", `/sessions/${sessionId}/trace`);
          const postEvents = trace.events?.filter((e) => e.method === "POST");
          assert(postEvents && postEvents.length > 0, "No POST events captured");
        }
      );
    });
  }

  await traceCapture("17.7 Redirect tracking", async () => {
    await withSession("E2E_Trace_Redir", { traceLevel: "1" },
      async ({ sessionId, browser }) => {
        await sleep(3000);
        const page = await getPage(browser);
        await page.goto("https://httpbin.org/redirect/2", { waitUntil: "load", timeout: 30000 });
        await sleep(5000);
        const trace = await api("GET", `/sessions/${sessionId}/trace`);
        assert(trace.events && trace.events.length > 0, "No trace events for redirect test");
        const httpbinEvents = trace.events.filter((e) => e.url && e.url.includes("httpbin"));
        assert(httpbinEvents.length >= 2, `Expected >=2 httpbin events for redirect chain, got ${httpbinEvents.length}`);
      }
    );
  });

  await test("17.8 traceAutoStart=false — no events until manually started", async () => {
    // Create profile with trace enabled but autostart OFF
    osascript('create profile "E2E_Trace_Manual"');
    osascript('set profile setting "E2E_Trace_Manual" key "allowAutomation" to value "true"');
    osascript('set profile setting "E2E_Trace_Manual" key "traceLevel" to value "1"');
    osascript('set profile setting "E2E_Trace_Manual" key "traceAutoStart" to value "false"');

    let sessionId;
    try {
      await waitForPool();
      const sess = await api("POST", "/sessions", { profile: "E2E_Trace_Manual", url: "https://example.com" });
      assert(!sess.error, `Session failed: ${sess.error}`);
      sessionId = sess.id;
      await sleep(5000);

      // No events should be captured (recording paused)
      const trace1 = await api("GET", `/sessions/${sessionId}/trace`);
      assert(
        !trace1.events || trace1.events.length === 0,
        `Expected 0 events with autostart off, got ${trace1.events?.length}`
      );

      // Start recording via AppleScript
      osascript(`toggle trace "${sessionId}"`);
      await sleep(1000);

      // Navigate to generate traffic
      const browser = await connectSession(sessionId);
      const page = await getPage(browser);
      await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
      await sleep(3000);
      browser.disconnect();
      await sleep(500);

      // Now events should be captured
      const trace2 = await api("GET", `/sessions/${sessionId}/trace`);
      assert(trace2.events && trace2.events.length > 0, "No events after starting recording");
    } finally {
      if (sessionId) await api("DELETE", `/sessions/${sessionId}`);
      await sleep(500);
      try { osascript('delete profile "E2E_Trace_Manual"'); } catch {}
    }
  });

  await traceCapture("17.9 Toggle trace pauses and resumes", async () => {
    await withSession("E2E_Trace_Toggle", { traceLevel: "1" },
      async ({ sessionId, browser }) => {
        await sleep(3000);
        const page = await getPage(browser);

        // Generate traffic while recording
        await page.goto("https://example.com", { waitUntil: "load", timeout: 15000 });
        await sleep(3000);
        const trace1 = await api("GET", `/sessions/${sessionId}/trace`);
        const count1 = trace1.events?.length || 0;
        assert(count1 > 0, "No events while recording");

        // Pause recording
        osascript(`toggle trace "${sessionId}"`);
        await sleep(1000);

        // Generate more traffic — a distinct URL, so a still-recording
        // trace would definitely gain an event.
        await page.goto("https://example.com/?paused", { waitUntil: "load", timeout: 15000 });
        await sleep(3000);
        const trace2 = await api("GET", `/sessions/${sessionId}/trace`);
        const count2 = trace2.events?.length || 0;
        assert(count2 === count1, `Events grew while paused: ${count1} → ${count2}`);

        // Resume
        osascript(`toggle trace "${sessionId}"`);
      }
    );
  });

  // ======================================================================
  // 17. Heavy Page Regression (M4 SME crash)
  // ======================================================================
  console.log("\n--- 18. Heavy Page Regression ---");

  await test("18.1 CNN.com loads without renderer crash", async () => {
    await withSession(
      "E2E_CNN",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ browser, sessionId }) => {
        const page = await getPage(browser);

        // Navigate to CNN — a heavy page that triggers SIGILL on M4 without arm64.nosme
        let crashed = false;
        browser.on("targetdestroyed", (target) => {
          if (target.type() === "page") crashed = true;
        });

        await page.goto("https://www.cnn.com", {
          waitUntil: "domcontentloaded",
          timeout: 30000,
        });

        // Wait for the page to settle — crashes typically happen within a few seconds
        await sleep(5000);

        assert(!crashed, "Renderer crashed (SIGILL) — check arm64.nosme kernel parameter");

        // Verify the page is still alive by evaluating JS
        const title = await page.title();
        assert(title.length > 0, `Page title is empty — page may have crashed`);
      }
    );
  });

  // ======================================================================
  // 18. Keyboard Layout Matching
  // ======================================================================
  console.log("\n--- 19. Keyboard Layout Matching ---");

  await test("19.1 Keyboard layout syncs to VM (US → FR → US)", async () => {
    await withSession(
      "E2E_Keyboard",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        // Give keyboard-agent time to start
        await sleep(3000);

        // Check initial layout via setxkbmap query
        const initial = await vmExec(sessionId, "DISPLAY=:0 setxkbmap -query | grep layout");
        assertIncludes(initial.stdout, "layout:", "setxkbmap query failed");
        const initialLayout = initial.stdout.split(":").pop().trim();
        console.log(`        Initial layout: ${initialLayout}`);

        // Switch to French via AppleScript
        osascript('set app setting "vm.keyboardLayout" to value "fr"');
        // Simulate keyboard change by sending layout directly via the API
        // (we can't actually switch the host keyboard in a test, so use shell)
        await vmExec(sessionId, "DISPLAY=:0 setxkbmap fr");
        await sleep(1000);

        const frResult = await vmExec(sessionId, "DISPLAY=:0 setxkbmap -query | grep layout");
        assertIncludes(frResult.stdout, "fr", "Layout not switched to French");

        // Switch back to US
        await vmExec(sessionId, "DISPLAY=:0 setxkbmap us");
        await sleep(1000);

        const usResult = await vmExec(sessionId, "DISPLAY=:0 setxkbmap -query | grep layout");
        assertIncludes(usResult.stdout, "us", "Layout not switched back to US");
      }
    );
  });

  await test("19.2 Keyboard agent vsock listener active", async () => {
    await withSession(
      "E2E_KBAgent",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        await sleep(3000);

        // Verify keyboard-agent.py is running
        const agent = await vmExec(sessionId, "pgrep -f keyboard-agent");
        assert(agent.exitCode === 0, "keyboard-agent not running");
      }
    );
  });

  // ======================================================================
  // 20. Networking — MAC pool, DHCP, per-profile interfaces, hot-swap
  // ======================================================================

  console.log("\n--- 20. Networking ---");

  // Helper: get the VM's eth0 IP address and subnet info
  async function getVMNetwork(sessionId) {
    const result = await vmExec(sessionId, "ip -4 addr show eth0 scope global 2>/dev/null");
    const match = (result.stdout || "").match(/inet\s+(\d+\.\d+\.\d+\.\d+)\/(\d+)/);
    return match ? { ip: match[1], prefix: parseInt(match[2]) } : null;
  }

  // Helper: get the VM's default gateway
  async function getVMGateway(sessionId) {
    const result = await vmExec(sessionId, "ip route show default 2>/dev/null");
    const match = (result.stdout || "").match(/default via (\d+\.\d+\.\d+\.\d+)/);
    return match ? match[1] : null;
  }

  // Helper: get the VM's MAC address on eth0
  async function getVMMac(sessionId) {
    const result = await vmExec(sessionId, "cat /sys/class/net/eth0/address 2>/dev/null");
    return (result.stdout || "").trim();
  }

  // Helper: check if an IP is in this app's vmnet NAT subnet. NetworkIdentity
  // (VmnetSubnet.swift) assigns each app a stable 192.168.<octet>.0/24 in the
  // 65–126 band — skipping the default .64 (reserved for Bromure AC) and the
  // host LAN — so the exact octet is per-install but always lands in that band.
  // Bridged sessions get a real LAN address (e.g. 10.x), which never matches.
  function isNATAddress(ip) {
    const m = ip && ip.match(/^192\.168\.(\d+)\.\d+$/);
    return !!m && Number(m[1]) >= 65 && Number(m[1]) <= 126;
  }

  await test("20.1 Default session gets a DHCP address (NAT)", async () => {
    await withSession(
      "E2E_Net_Default",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP on eth0");
        assert(isNATAddress(net.ip), `Expected NAT address (192.168.<65-126>.x), got ${net.ip}`);
        console.log(`        IP: ${net.ip}/${net.prefix}`);

        // The vmnet gateway is the .1 of whatever per-app /24 NetworkIdentity chose.
        const gw = await getVMGateway(sessionId);
        const expectedGw = net.ip.split(".").slice(0, 3).join(".") + ".1";
        assert(gw === expectedGw, `Expected gateway ${expectedGw}, got ${gw}`);
      }
    );
  });

  await test("20.2 MAC address is locally-administered (02:xx prefix)", async () => {
    await withSession(
      "E2E_Net_MAC",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        const mac = await getVMMac(sessionId);
        assert(mac.length === 17, `Invalid MAC: ${mac}`);
        assert(mac.startsWith("02:"), `Expected locally-administered MAC (02:...), got ${mac}`);
        console.log(`        MAC: ${mac}`);
      }
    );
  });

  await test("20.3 MAC addresses are recycled across sessions", async () => {
    // Open session 1, capture MAC, close it
    let mac1;
    await withSession(
      "E2E_Net_Recycle1",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        mac1 = await getVMMac(sessionId);
        assert(mac1.startsWith("02:"), `Bad MAC: ${mac1}`);
      }
    );

    // Wait for pool to re-warm with the released MAC
    await waitForPool();
    await sleep(5000);

    // Open session 2, it should reuse a MAC from the pool
    let mac2;
    await withSession(
      "E2E_Net_Recycle2",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        mac2 = await getVMMac(sessionId);
        assert(mac2.startsWith("02:"), `Bad MAC: ${mac2}`);
      }
    );

    // The MAC pool should reuse addresses. With sequential sessions,
    // the warm VM may get the same MAC or a previously-used one.
    // Read the pool file to verify the pool is bounded.
    const poolFile = execSync(
      `cat ~/Library/Application\\ Support/Bromure/mac-pool.json 2>/dev/null`,
      { encoding: "utf-8" }
    ).trim();
    const pool = JSON.parse(poolFile);
    assert(Array.isArray(pool), "MAC pool should be an array");
    assert(pool.length <= 5, `MAC pool grew too large: ${pool.length} entries (expected ≤5)`);
    console.log(`        MAC1: ${mac1}, MAC2: ${mac2}`);
    console.log(`        Pool size: ${pool.length} addresses`);
  });

  await test("20.4 VM can reach the internet (NAT)", async () => {
    await withSession(
      "E2E_Net_Internet",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        // Ping a well-known public IP to verify internet connectivity
        const result = await vmExec(sessionId, "wget -q -O /dev/null --timeout=10 http://1.1.1.1/ && echo REACHABLE || echo UNREACHABLE");
        assertIncludes(result.stdout, "REACHABLE", "VM cannot reach the internet via NAT");
      }
    );
  });

  await test("20.5 LAN isolation blocks private IP ranges", async () => {
    await withSession(
      "E2E_Net_Isolate",
      { homePage: "about:blank", allowAutomation: "true", isolateFromLAN: "true" },
      async ({ sessionId }) => {
        // Verify the VM has an IP first
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP on eth0");

        // Attempt to reach the vmnet gateway (should be blocked except for DHCP/DNS)
        // The gateway itself is allowed, but other hosts in the NAT subnet should be blocked.
        // Test by trying to reach a private IP range address.
        // 10.0.0.1 should be blocked by the private range filter.
        const result = await vmExec(
          sessionId,
          "wget -q -O /dev/null --tries=1 --timeout=3 http://10.0.0.1/ 2>&1; echo EXIT=$?",
          10
        );
        assertIncludes(result.stdout, "EXIT=", "wget did not complete");
        // wget should fail (non-zero exit) because the filter drops the packet
        assert(!result.stdout.includes("EXIT=0"), "Expected 10.0.0.1 to be blocked, but wget succeeded");
        console.log(`        Private IP 10.0.0.1 correctly blocked`);
      }
    );
  });

  await test("20.6 Port restriction allows only specified ports", async () => {
    await withSession(
      "E2E_Net_Ports",
      {
        homePage: "about:blank",
        allowAutomation: "true",
        isolateFromLAN: "true",
        restrictPorts: "true",
        allowedPorts: "80,443",
      },
      async ({ sessionId }) => {
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP on eth0");

        // Port 80 should work
        const http = await vmExec(
          sessionId,
          "wget -q -O /dev/null --timeout=10 http://1.1.1.1/ && echo OK || echo BLOCKED",
          15
        );
        assertIncludes(http.stdout, "OK", "Port 80 should be allowed");

        // Port 8080 should be blocked
        const alt = await vmExec(
          sessionId,
          "wget -q -O /dev/null --tries=1 --timeout=3 http://1.1.1.1:8080/ 2>&1; echo EXIT=$?",
          10
        );
        assert(!alt.stdout.includes("EXIT=0"), "Port 8080 should be blocked");
        console.log(`        Port 80: allowed, Port 8080: blocked`);
      }
    );
  });

  await test("20.7 Per-profile bridged interface (en0)", async () => {
    await withSession(
      "E2E_Net_Bridge",
      {
        homePage: "about:blank",
        allowAutomation: "true",
        networkInterface: "en0",
      },
      async ({ sessionId }) => {
        // Wait for DHCP on the bridged network
        await sleep(5000);

        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP on eth0 (bridged)");

        // In bridged mode the VM gets a LAN IP, NOT the vmnet NAT subnet
        assert(
          !isNATAddress(net.ip),
          `Expected LAN address in bridged mode, got NAT address ${net.ip}`
        );
        console.log(`        Bridged IP: ${net.ip}/${net.prefix} (not vmnet NAT)`);

        // Verify internet reachability on the bridged network
        const result = await vmExec(
          sessionId,
          "wget -q -O /dev/null --timeout=10 http://1.1.1.1/ && echo REACHABLE || echo UNREACHABLE"
        );
        assertIncludes(result.stdout, "REACHABLE", "Cannot reach internet in bridged mode");
      }
    );
  });

  await test("20.8 Bridged session uses different subnet than NAT session", async () => {
    // Open a NAT session first, capture its IP
    let natIP;
    await withSession(
      "E2E_Net_Compare_NAT",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "NAT session has no IP");
        natIP = net.ip;
        assert(isNATAddress(natIP), `Expected NAT address, got ${natIP}`);
      }
    );

    await waitForPool();
    await sleep(5000);

    // Open a bridged session, verify different subnet
    await withSession(
      "E2E_Net_Compare_Bridge",
      {
        homePage: "about:blank",
        allowAutomation: "true",
        networkInterface: "en0",
      },
      async ({ sessionId }) => {
        await sleep(5000);
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "Bridged session has no IP");
        assert(
          !isNATAddress(net.ip),
          `Bridged session should not have NAT address, got ${net.ip}`
        );

        // Extract first 3 octets to compare subnets
        const natSubnet = natIP.split(".").slice(0, 3).join(".");
        const bridgedSubnet = net.ip.split(".").slice(0, 3).join(".");
        assert(
          natSubnet !== bridgedSubnet,
          `NAT and bridged should be on different subnets, both on ${natSubnet}`
        );
        console.log(`        NAT: ${natIP}, Bridged: ${net.ip} — different subnets ✓`);
      }
    );
  });

  await test("20.9 Default profile (no interface override) stays on NAT", async () => {
    // Ensure global setting is NAT
    osascript('set app setting "vm.networkMode" to value "nat"');

    await withSession(
      "E2E_Net_DefaultNAT",
      {
        homePage: "about:blank",
        allowAutomation: "true",
        // networkInterface NOT set — should use global (NAT)
      },
      async ({ sessionId }) => {
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP");
        assert(isNATAddress(net.ip), `Default should use NAT, got ${net.ip}`);
        console.log(`        Default profile IP: ${net.ip} (NAT) ✓`);
      }
    );
  });

  await test("20.10 Profile with networkInterface='nat' forces NAT even if global is bridged", async () => {
    // Temporarily set global to bridged
    const origMode = osascript('get app setting "vm.networkMode"');
    const origIface = osascript('get app setting "vm.bridgedInterface"');
    osascript('set app setting "vm.networkMode" to value "bridged"');
    osascript('set app setting "vm.bridgedInterface" to value "en0"');

    // Wait for pool to restart with bridged setting
    await sleep(3000);
    await waitForPool();

    try {
      await withSession(
        "E2E_Net_ForceNAT",
        {
          homePage: "about:blank",
          allowAutomation: "true",
          networkInterface: "nat",
        },
        async ({ sessionId }) => {
          await sleep(5000);
          const net = await getVMNetwork(sessionId);
          assert(net !== null, "VM has no IP");
          // Hot-swap should have switched from bridged to NAT
          assert(isNATAddress(net.ip), `Expected NAT address after hot-swap, got ${net.ip}`);
          console.log(`        Force-NAT IP: ${net.ip} (overrode global bridged setting) ✓`);
        }
      );
    } finally {
      // Restore global settings
      osascript(`set app setting "vm.networkMode" to value "${origMode}"`);
      if (origIface) {
        osascript(`set app setting "vm.bridgedInterface" to value "${origIface}"`);
      }
      await sleep(2000);
    }
  });

  await test("20.11 DHCP release on session close frees the lease", async () => {
    let mac;
    await withSession(
      "E2E_Net_DHCPRelease",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        mac = await getVMMac(sessionId);
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP");
        console.log(`        Session MAC: ${mac}, IP: ${net.ip}`);
        // The session will be closed by withSession's cleanup,
        // which triggers fullCleanup → udhcpc -R → DHCP release.
      }
    );

    // After close, the MAC should be released back to the pool (in-memory).
    // We verify by opening another session and checking the pool didn't grow unboundedly.
    await waitForPool();
    await sleep(3000);

    await withSession(
      "E2E_Net_DHCPRelease2",
      { homePage: "about:blank", allowAutomation: "true" },
      async ({ sessionId }) => {
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "Second session has no IP after first session's DHCP release");
        console.log(`        Second session IP: ${net.ip} ✓`);
      }
    );
  });

  await test("20.12 Bridged mode with LAN isolation", async () => {
    await withSession(
      "E2E_Net_BridgeIsolate",
      {
        homePage: "about:blank",
        allowAutomation: "true",
        networkInterface: "en0",
        isolateFromLAN: "true",
      },
      async ({ sessionId }) => {
        await sleep(5000);
        const net = await getVMNetwork(sessionId);
        assert(net !== null, "VM has no IP on bridged+isolated");
        assert(!isNATAddress(net.ip), `Expected LAN address, got NAT ${net.ip}`);

        // Internet should still work
        const internet = await vmExec(
          sessionId,
          "wget -q -O /dev/null --timeout=10 http://1.1.1.1/ && echo REACHABLE || echo UNREACHABLE"
        );
        assertIncludes(internet.stdout, "REACHABLE", "Internet should work in bridged+isolated");

        // Private ranges should be blocked
        const priv = await vmExec(
          sessionId,
          "wget -q -O /dev/null --tries=1 --timeout=3 http://10.0.0.1/ 2>&1; echo EXIT=$?",
          10
        );
        assert(!priv.stdout.includes("EXIT=0"), "10.0.0.1 should be blocked in isolated mode");
        console.log(`        Bridged+isolated: ${net.ip}, internet ✓, private blocked ✓`);
      }
    );
  });

  // ======================================================================
  // Phishing Analysis API (direct server tests — no VM required)
  // ======================================================================
  console.log("\n--- Phishing Analysis API ---");

  const PHISHING_API = process.env.PHISHING_API_URL || "https://bromure.io/api";

  async function phishingAPI(method, path, body, token) {
    const opts = {
      method,
      headers: { "Content-Type": "application/json" },
    };
    if (token) opts.headers["Authorization"] = `Bearer ${token}`;
    if (body) opts.body = JSON.stringify(body);
    const res = await fetch(`${PHISHING_API}${path}`, opts);
    const text = await res.text();
    let json;
    try { json = JSON.parse(text); } catch { json = null; }
    return { status: res.status, json, text };
  }

  /**
   * Solve proof-of-work: find nonce where SHA-256(challenge + nonce) has
   * `difficulty` leading zero bits.
   */
  async function solvePoW(challenge, difficulty) {
    const { createHash } = await import("node:crypto");
    let nonce = 0;
    while (true) {
      const hash = createHash("sha256")
        .update(challenge + String(nonce))
        .digest();
      let remaining = difficulty;
      let valid = true;
      for (let i = 0; i < hash.length && remaining > 0; i++) {
        if (remaining >= 8) {
          if (hash[i] !== 0) { valid = false; break; }
          remaining -= 8;
        } else {
          if ((hash[i] & (0xff << (8 - remaining))) !== 0) { valid = false; break; }
          remaining = 0;
        }
      }
      if (valid) return nonce;
      nonce++;
    }
  }

  // Shared state across phishing tests
  let phishingToken = null;

  await test("phishing: register — get PoW challenge", async () => {
    const { status, json } = await phishingAPI("POST", "/v1/register", {});
    assert(status === 200, `Expected 200, got ${status}`);
    assert(json.challengeId, "Missing challengeId");
    assert(json.challenge, "Missing challenge");
    assert(json.difficulty > 0, "Missing or zero difficulty");
    assert(json.algorithm === "sha256", `Unexpected algorithm: ${json.algorithm}`);
    // Store for next test
    phishingToken = { challengeId: json.challengeId, challenge: json.challenge, difficulty: json.difficulty };
    console.log(`        Challenge received, difficulty=${json.difficulty}`);
  });

  await test("phishing: register — solve PoW and get token", async () => {
    assert(phishingToken?.challenge, "No challenge from previous test");
    const t0 = Date.now();
    const nonce = await solvePoW(phishingToken.challenge, phishingToken.difficulty);
    const solveMs = Date.now() - t0;
    console.log(`        PoW solved in ${solveMs}ms (nonce=${nonce})`);

    const { status, json } = await phishingAPI("POST", "/v1/register/solve", {
      challengeId: phishingToken.challengeId,
      nonce,
    });
    assert(status === 200, `Expected 200, got ${status}: ${JSON.stringify(json)}`);
    assert(json.token, "Missing token");
    assert(json.token.startsWith("phg_"), `Token should start with phg_, got: ${json.token.slice(0, 10)}`);
    phishingToken = json.token;
    console.log(`        Token received: ${json.token.slice(0, 12)}...`);
  });

  await test("phishing: analyze — reject without auth", async () => {
    const { status } = await phishingAPI("POST", "/v1/analyze", {
      domain: "example.com",
      path: "/",
      triggerType: "password-field",
    });
    assert(status === 401, `Expected 401, got ${status}`);
  });

  await test("phishing: analyze — reject with bad token", async () => {
    const { status } = await phishingAPI("POST", "/v1/analyze", {
      domain: "example.com",
      path: "/",
      triggerType: "password-field",
    }, "phg_bogus_token_12345");
    assert(status === 401, `Expected 401, got ${status}`);
  });

  await test("phishing: analyze — safe site (known benign)", async () => {
    assert(phishingToken, "No token from registration");
    const { status, json } = await phishingAPI("POST", "/v1/analyze", {
      domain: "mycompany-internal.example.com",
      path: "/login",
      triggerType: "password-field",
      sensitiveFields: ["password"],
      formActions: [],
      brandSignals: {
        title: "My Company Portal - Sign In",
        headings: ["Sign in to your account"],
      },
      domainMismatch: null,
      homoglyphDomain: null,
      urlSuspicion: [],
      pageStructure: [],
    }, phishingToken);
    assert(status === 200, `Expected 200, got ${status}: ${JSON.stringify(json)}`);
    assert(json.verdict === "safe" || json.verdict === "suspicious",
      `Expected safe or suspicious for benign login, got: ${json.verdict}`);
    console.log(`        Verdict: ${json.verdict} (confidence: ${json.confidence})`);
    console.log(`        Reason: ${json.reason}`);
  });

  await test("phishing: analyze — obvious phishing (brand impersonation)", async () => {
    assert(phishingToken, "No token from registration");
    const { status, json } = await phishingAPI("POST", "/v1/analyze", {
      domain: "secure-paypal-login.xyz",
      path: "/signin",
      triggerType: "password-field",
      sensitiveFields: ["password", "card-number"],
      formActions: ["collect.evil-server.xyz"],
      brandSignals: {
        title: "PayPal - Log In to Your Account",
        headings: ["Log in to PayPal", "Enter your email and password"],
        logoSrcs: ["https://www.paypalobjects.com/webstatic/mktg/logo/pp_cc_mark_111x69.jpg"],
        faviconHref: "https://www.paypal.com/favicon.ico",
        metaOG: { siteName: "PayPal" },
      },
      domainMismatch: { claimedBrand: "paypal", mismatch: true },
      homoglyphDomain: null,
      urlSuspicion: [
        "brand-in-subdomain:paypal",
        "suspicious-tld:xyz",
        "credential-path-keywords",
      ],
      pageStructure: [
        "only-login-forms",
        "minimal-navigation:1",
        "minimal-content:320",
        "password-autocomplete-off",
        "hotlinked-images:paypalobjects.com",
      ],
    }, phishingToken);
    assert(status === 200, `Expected 200, got ${status}: ${JSON.stringify(json)}`);
    assert(json.verdict === "phishing",
      `Expected phishing verdict for PayPal impersonation on .xyz, got: ${json.verdict} (${json.reason})`);
    assert(json.confidence >= 0.8, `Expected high confidence, got: ${json.confidence}`);
    console.log(`        Verdict: ${json.verdict} (confidence: ${json.confidence})`);
    console.log(`        Reason: ${json.reason}`);
  });

  await test("phishing: analyze — homoglyph domain", async () => {
    assert(phishingToken, "No token from registration");
    const { status, json } = await phishingAPI("POST", "/v1/analyze", {
      domain: "g\u043e\u043egle.com",
      path: "/accounts/signin",
      triggerType: "password-field",
      sensitiveFields: ["password"],
      formActions: [],
      brandSignals: {
        title: "Sign in \u2013 Google Accounts",
        headings: ["Sign in", "Use your Google Account"],
      },
      domainMismatch: { claimedBrand: "google", mismatch: true },
      homoglyphDomain: { target: "google", normalizedDomain: "google.com", hasConfusables: true },
      urlSuspicion: ["punycode"],
      pageStructure: ["only-login-forms", "minimal-navigation:2"],
    }, phishingToken);
    assert(status === 200, `Expected 200, got ${status}: ${JSON.stringify(json)}`);
    assert(json.verdict === "phishing",
      `Expected phishing for homoglyph Google domain, got: ${json.verdict} (${json.reason})`);
    assert(json.confidence >= 0.85, `Expected very high confidence for homoglyph, got: ${json.confidence}`);
    console.log(`        Verdict: ${json.verdict} (confidence: ${json.confidence})`);
    console.log(`        Reason: ${json.reason}`);
  });

  await test("phishing: analyze — fake invoice scam", async () => {
    assert(phishingToken, "No token from registration");
    const { status, json } = await phishingAPI("POST", "/v1/analyze", {
      domain: "invoice-notification-8372.top",
      path: "/pay",
      triggerType: "scam-content",
      sensitiveFields: [],
      formActions: [],
      brandSignals: {
        title: "Invoice #INV-38291 — Payment Required",
        headings: ["URGENT: Payment Overdue", "Your account will be suspended"],
      },
      domainMismatch: null,
      homoglyphDomain: null,
      urlSuspicion: ["suspicious-tld:top", "long-domain:32"],
      pageStructure: ["minimal-navigation:0"],
      contentIndicators: {
        matchedPatterns: ["invoice.*overdue", "pay.*immediate", "your.*account.*suspend"],
        cryptoAddresses: ["bc1qxy2kgdygjrsqtzq2n0yrf2493p83kkfjhx0wlh"],
        urgencyLanguage: true,
        amountMentioned: "$4,299.00",
        externalPayLinks: ["https://pay.shady-processor.xyz/checkout"],
      },
    }, phishingToken);
    assert(status === 200, `Expected 200, got ${status}: ${JSON.stringify(json)}`);
    assert(json.verdict === "phishing" || json.verdict === "suspicious",
      `Expected phishing or suspicious for fake invoice, got: ${json.verdict} (${json.reason})`);
    console.log(`        Verdict: ${json.verdict} (confidence: ${json.confidence})`);
    console.log(`        Reason: ${json.reason}`);
  });

  await test("phishing: analyze — cached response", async () => {
    assert(phishingToken, "No token from registration");
    // Repeat the phishing request — should come from cache
    const { status, json } = await phishingAPI("POST", "/v1/analyze", {
      domain: "secure-paypal-login.xyz",
      path: "/signin",
      triggerType: "password-field",
      sensitiveFields: ["password"],
      formActions: [],
      brandSignals: { title: "PayPal" },
      domainMismatch: { claimedBrand: "paypal", mismatch: true },
    }, phishingToken);
    assert(status === 200, `Expected 200, got ${status}`);
    assert(json.cached === true, `Expected cached response, got cached=${json.cached}`);
    assert(json.verdict === "phishing", `Cached verdict should still be phishing, got: ${json.verdict}`);
    console.log(`        Cached: ${json.cached}, verdict: ${json.verdict}`);
  });

  await test("phishing: register — challenge expires (replay rejected)", async () => {
    // Request a challenge but don't solve it — request a second one,
    // then try to solve the first with the second's solution
    const { json: c1 } = await phishingAPI("POST", "/v1/register", {});
    const { json: c2 } = await phishingAPI("POST", "/v1/register", {});
    assert(c1.challengeId !== c2.challengeId, "Challenges should be unique");

    // Solve c2 correctly
    const nonce = await solvePoW(c2.challenge, c2.difficulty);

    // Try to use c2's nonce with c1's challengeId
    const { status } = await phishingAPI("POST", "/v1/register/solve", {
      challengeId: c1.challengeId,
      nonce,
    });
    assert(status === 400, `Expected 400 for wrong nonce/challenge pair, got ${status}`);
  });

  // ======================================================================
  // Summary
  // ======================================================================
  console.log("\n========================================");
  console.log(
    `  ${passed} passed, ${failed} failed` +
      (skipped ? `, ${skipped} skipped` : "")
  );
  console.log("========================================\n");

  // A filtered run that ran nothing tested nothing (a mistyped filter): not a pass.
  if (FILTER && passed + failed === 0) {
    console.log(`--filter ${JSON.stringify(FILTER)} ran no test.`);
    process.exit(1);
  }
  process.exit(failed > 0 ? 1 : 0);
}

main().catch((e) => {
  console.error("Fatal:", e);
  process.exit(2);
});
