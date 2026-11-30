// Finding: in fat-client mode, the e2e's section 28 checked Bromure's shared
// image while the app boots AC's own copy, so its skip/run verdict was about
// an image the app doesn't use. The resolver must match
// WorkspaceBrowserController.resolveStorageDir().
//
// Run: node --test Tests/browser-image-dir.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { resolveBrowserImageDir, stampedVersion, BROWSER_BOOT_FILES } from "./browser-image-dir.mjs";

const HOME = "/h";
const SHARED = `${HOME}/Library/Application Support/Bromure`;
const AC = `${HOME}/Library/Application Support/BromureAC/browser`;

/** A fake filesystem: dirs → { complete, version (string written, or undefined) }. */
function fs(dirs) {
  const files = new Map();
  for (const [dir, { complete = true, version }] of Object.entries(dirs)) {
    for (const f of complete ? BROWSER_BOOT_FILES : BROWSER_BOOT_FILES.slice(1)) files.set(`${dir}/${f}`, "");
    if (version !== undefined) files.set(`${dir}/image-version`, version);
  }
  return {
    exists: (p) => files.has(p),
    readFile: (p) => { if (!files.has(p)) throw new Error("ENOENT"); return files.get(p); },
  };
}
const resolve = (fatClient, dirs) => resolveBrowserImageDir({ home: HOME, fatClient, ...fs(dirs) });

test("fat client prefers AC's own image even when the shared one is complete and newer", () => {
  assert.equal(resolve(true, { [SHARED]: { version: "9" }, [AC]: { version: "1" } }), AC);
});

test("fat client falls back to the shared image when AC's copy is incomplete", () => {
  assert.equal(resolve(true, { [SHARED]: {}, [AC]: { complete: false } }), SHARED);
  assert.equal(resolve(true, { [SHARED]: {} }), SHARED);
});

test("local mode: shared first, unless AC's copy is strictly newer", () => {
  assert.equal(resolve(false, { [SHARED]: { version: "3" }, [AC]: { version: "3" } }), SHARED);
  assert.equal(resolve(false, { [SHARED]: { version: "3" }, [AC]: { version: "4" } }), AC);
  // Unstamped counts as 0.
  assert.equal(resolve(false, { [SHARED]: {}, [AC]: { version: "1" } }), AC);
  assert.equal(resolve(false, { [SHARED]: {}, [AC]: {} }), SHARED);
});

test("local mode: the only complete dir wins; none → null", () => {
  assert.equal(resolve(false, { [AC]: {} }), AC);
  assert.equal(resolve(false, { [SHARED]: { complete: false }, [AC]: { complete: false } }), null);
  assert.equal(resolve(true, {}), null);
});

test("stampedVersion parses like Swift's Int() after trimming", () => {
  const { readFile } = fs({ "/a": { version: " 12\n" }, "/b": { version: "1.5" }, "/c": { version: "" } });
  assert.equal(stampedVersion("/a", readFile), 12);
  assert.equal(stampedVersion("/b", readFile), null);
  assert.equal(stampedVersion("/c", readFile), null);
  assert.equal(stampedVersion("/missing", readFile), null);
});
