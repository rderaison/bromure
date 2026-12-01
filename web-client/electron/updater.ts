// Windows updates, the way Bromure Sidecar for Windows does them
// (sidecar/internal/updater): a JSON feed, a download checked against its
// SHA-256, and the per-user installer run silently (installer/BromureClient.nsi
// stops the app, replaces it and starts it again).
//
// Feed (written by scripts/installer-win.sh, published by
// Jenkinsfile.client-windows with tools/release-upload.mjs):
//
//   {"version": "1.2.3", "url": "https://…/BromureClient-1.2.3-x64-setup.exe",
//    "sha256": "…", "arm64": {"url": "…", "sha256": "…"}}
//
// No Electron in here: main.ts supplies fetch and the dialogs, tests a stub.

import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

/** Where Jenkinsfile.client-windows publishes the feed. */
export const DEFAULT_FEED = 'https://dl.bromure.io/releases-client-windows/latest.json';
/** Overrides the feed URL; set but empty turns updates off. */
export const FEED_ENV = 'BROMURE_CLIENT_UPDATE_FEED';
/** Two minutes after start, then every 12 hours (as the Sidecar). */
export const FIRST_CHECK_MS = 2 * 60_000;
export const CHECK_EVERY_MS = 12 * 3_600_000;
/** How long after start the previous update's download is removed. */
export const SWEEP_AFTER_MS = 30_000;

const MAX_FEED = 1 << 20;
const MAX_INSTALLER = 512 << 20;

export interface Release { version: string; url: string; sha256: string }
export type Fetch = (url: string, init?: { signal?: AbortSignal }) => Promise<Response>;

export function feedURL(env: Record<string, string | undefined> = process.env): string {
  const v = env[FEED_ENV];
  return v === undefined ? DEFAULT_FEED : v.trim();
}

function parts(v: string): number[] {
  return v.replace(/^v/, '').split(/[-+]/)[0].split('.').map(p => parseInt(p, 10) || 0);
}

/** Dotted versions ("1.10.0" > "1.9.2"); a pre-release suffix is ignored. */
export function newer(candidate: string, current: string): boolean {
  if (!current) return false;
  const a = parts(candidate), b = parts(current);
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const x = a[i] ?? 0, y = b[i] ?? 0;
    if (x !== y) return x > y;
  }
  return false;
}

/** This architecture's entry in a feed; null when it offers nothing newer
 *  than `current`. Throws on a feed that can't be trusted: an entry that is
 *  incomplete, not https, or that points away from the feed's own host. */
export function pickRelease(feed: unknown, arch: string, current: string, from: string): Release | null {
  if (!feed || typeof feed !== 'object') throw new Error('update feed: not an object');
  const f = feed as Record<string, any>;
  const sub = arch === 'arm64' && f.arm64 && typeof f.arm64 === 'object' ? f.arm64 : f;
  const r = { version: String(f.version ?? ''), url: String(sub.url ?? ''), sha256: String(sub.sha256 ?? '').toLowerCase() };
  if (!/^\d+(\.\d+){1,3}$/.test(r.version) || !/^[0-9a-f]{64}$/.test(r.sha256)) throw new Error('update feed: incomplete entry');
  let u: URL;
  try { u = new URL(r.url); } catch { throw new Error('update feed: incomplete entry'); }
  if (u.protocol !== 'https:') throw new Error('update feed: the installer is not on https');
  if (u.host !== new URL(from).host) throw new Error('update feed: the installer is on another host');
  return newer(r.version, current) ? r : null;
}

/** Reads the feed; null when updates are off or nothing newer is offered. */
export async function check(current: string, arch: string, fetch: Fetch, url = feedURL()): Promise<Release | null> {
  if (!url) return null;
  if (!url.startsWith('https://')) throw new Error('update feed: not on https');
  const resp = await fetch(url, { signal: AbortSignal.timeout(30_000) });
  if (resp.status !== 200) throw new Error(`update feed: HTTP ${resp.status}`);
  const body = Buffer.from(await resp.arrayBuffer());
  if (body.length > MAX_FEED) throw new Error('update feed: too large');
  return pickRelease(JSON.parse(body.toString('utf8')), arch, current, url);
}

// Each download gets its own folder under the temporary directory, and the
// installer in it has to outlive this process (it replaces the app): nobody
// is left to delete it afterwards. So the next start does, and so does the
// next download.
const UPDATE_DIR = 'bromure-client-update-';
/** The folders this process downloaded into: never swept from under it. */
const mine = new Set<string>();

/** Removes the folders earlier updates left in `tmp`; how many went. One
 *  whose installer is still running can't be removed yet (Windows keeps a
 *  running program's file): it goes at a later call. */
export function sweepDownloads(tmp = os.tmpdir()): number {
  let gone = 0, names: string[] = [];
  try { names = fs.readdirSync(tmp); } catch { return 0; }
  for (const name of names) {
    const dir = path.join(tmp, name);
    if (!name.startsWith(UPDATE_DIR) || mine.has(dir)) continue;
    try {
      if (!fs.lstatSync(dir).isDirectory()) continue;   // (not a link to somewhere else)
      fs.rmSync(dir, { recursive: true });
      gone++;
    } catch { /* in use, or not ours to remove */ }
  }
  return gone;
}

/** Downloads the installer into a fresh temporary folder and checks its
 *  SHA-256; its path. Nothing is left behind when the check fails. */
export async function download(r: Release, fetch: Fetch, tmp = os.tmpdir()): Promise<string> {
  const resp = await fetch(r.url, { signal: AbortSignal.timeout(15 * 60_000) });
  if (resp.status !== 200 || !resp.body) throw new Error(`download: HTTP ${resp.status}`);
  sweepDownloads(tmp);
  const dir = fs.mkdtempSync(path.join(tmp, UPDATE_DIR));
  mine.add(dir);
  const dst = path.join(dir, 'BromureClient-setup.exe');
  const hash = createHash('sha256');
  const out = await fs.promises.open(dst, 'wx');
  try {
    let size = 0;
    const reader = resp.body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > MAX_INSTALLER) { reader.cancel().catch(() => {}); throw new Error('download: too large'); }
      hash.update(value);
      await out.write(value);
    }
    await out.close();
    const got = hash.digest('hex');
    if (got !== r.sha256.toLowerCase()) throw new Error(`download: SHA-256 mismatch (${got})`);
    return dst;
  } catch (e) {
    await out.close().catch(() => {});
    fs.rmSync(dir, { recursive: true, force: true });
    mine.delete(dir);
    throw e;
  }
}
