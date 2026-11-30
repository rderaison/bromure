// Which dir the AC browser VM boots from, resolved exactly as
// WorkspaceBrowserController.resolveStorageDir() does, so the e2e's image
// checks look at the image the app actually uses.
//
//   1. Fat client (the browser is the client's, behind the tunnel): AC's own
//      copy whenever it is complete.
//   2. Otherwise Bromure Web's shared dir, unless AC's own copy is strictly
//      newer (BrowserImageInstaller.resolve; an unstamped image counts as 0).
//   3. Whichever single dir is complete; null when neither is.
import { existsSync, readFileSync } from "node:fs";

export const BROWSER_BOOT_FILES = ["linux-base.img", "vmlinuz", "initrd"];

/** The `image-version` stamp in `dir`, or null (BrowserImageInstaller.stampedVersion). */
export function stampedVersion(dir, readFile = (p) => readFileSync(p, "utf8")) {
  let raw;
  try { raw = readFile(`${dir}/image-version`); } catch { return null; }
  const s = String(raw).trim();
  // Swift's Int(_:) accepts an optional sign and digits only.
  return /^[+-]?\d+$/.test(s) ? Number(s) : null;
}

/**
 * home: the app's home (CFFIXED_USER_HOME for an isolated client).
 * fatClient: the browser runs with a remote proxy (fat-client mode).
 * exists/readFile: injectable for tests.
 */
export function resolveBrowserImageDir({ home, fatClient,
                                         exists = existsSync,
                                         readFile = (p) => readFileSync(p, "utf8") }) {
  const shared = `${home}/Library/Application Support/Bromure`;
  const ac = `${home}/Library/Application Support/BromureAC/browser`;
  const complete = (d) => BROWSER_BOOT_FILES.every((f) => exists(`${d}/${f}`));
  const acComplete = complete(ac);
  if (fatClient && acComplete) return ac;
  const sharedComplete = complete(shared);
  if (sharedComplete && acComplete) {
    return (stampedVersion(ac, readFile) ?? 0) > (stampedVersion(shared, readFile) ?? 0)
      ? ac : shared;
  }
  if (sharedComplete) return shared;
  if (acComplete) return ac;
  return null;
}
