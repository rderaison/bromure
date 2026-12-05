// This device's bromure.io identity and the server directory the connect
// window renders — P2PEnrollmentCoordinator + RemoteConnectModel's account
// half. Sign-in opens bromure.io/app/enroll with a one-shot `state` nonce;
// only a callback echoing that nonce completes it (an unsolicited link can't
// enroll this device into someone else's workspace):
//   Electron: the system browser, back on `bromure-client://enroll?code&api&state`
//   (its own scheme: `bromure://` belongs to the macOS app / Bromure).
//   Hosted:   this tab goes to the page (return_to=/client/) and comes back
//             with `#enroll?code=…&api=…&state=…`.
// After enrolling, the device publishes its SSH key (POST /v1/devices/ssh-key)
// so the user's servers authorize it without a password.

import {
  ControlPlane, normalizeApiBase, loadDeviceRecord, saveDeviceRecord, clearDeviceRecord, setCsrfToken,
  type DeviceInfo, type DeviceRecord,
} from '../../core/cloud/controlPlane';
import { idbGet, idbPut, idbDelete } from '../../core/ssh/keys';
import { electron, http, openExternal, shell, SITE_BASE, API_BASE } from '../../platform';
import { publicKeyLine } from '../../app/store';

export interface AccountSnapshot {
  record: DeviceRecord | null;
  loaded: boolean;
  busy: boolean;
  error: string | null;
  servers: DeviceInfo[];
  directoryLoading: boolean;
  /** The directory came back at least once since sign-in (so a server
   *  missing from `servers` really isn't there). */
  directoryLoaded: boolean;
  directoryError: string | null;
  /** Doc/screenshot stand-in (?connectdemo=1): no bromure.io calls. */
  demo: boolean;
}

const STATE_KEY = 'bromure.enroll.state';
const DEMO = typeof location !== 'undefined' && new URLSearchParams(location.search).get('connectdemo') === '1';

let snap: AccountSnapshot = {
  record: null, loaded: false, busy: false, error: null, servers: [], directoryLoading: false, directoryLoaded: false, directoryError: null, demo: DEMO,
};
const listeners = new Set<() => void>();
function set(patch: Partial<AccountSnapshot>) { snap = { ...snap, ...patch }; for (const l of [...listeners]) l(); }

let directoryEverLoaded = false;
let firstLoad401Retries = 0;
let timer: ReturnType<typeof setInterval> | null = null;
let watchers = 0;

export const account = {
  get: () => snap,
  subscribe(l: () => void) { listeners.add(l); return () => { listeners.delete(l); }; },

  signedIn: () => !!snap.record,
  label: () => snap.record ? (snap.record.orgSlug || 'bromure.io') : null,
  controlPlane: () => snap.record ? new ControlPlane(snap.record.apiBase, http) : null,

  async load() {
    if (DEMO) {
      set({
        loaded: true,
        record: { deviceId: 'demo-client', deviceToken: 'demo', apiBase: 'https://bromure.io/api', deviceName: 'This device', enrolledAt: new Date().toISOString(), orgSlug: 'Pothos & Co.' },
        servers: [{ id: 'd-build-7f2c', name: 'build-server', capability: 'server', revoked: false, online: true, lastSeenAt: null, self: false, sshUsername: 'sonya' }],
      });
      return;
    }
    const record = (await loadDeviceRecord().catch(() => undefined)) ?? null;
    set({ record: snap.record ?? record, loaded: true });
  },

  /** Open the browser to the bromure.io enrollment handoff. */
  signIn() {
    const state = crypto.randomUUID().toUpperCase();
    // The API this sign-in talks to is bound HERE, with the nonce: the callback's
    // own `api=` can't redirect enrollment (and the one-shot code) elsewhere.
    const pending: PendingSignIn = { state, api: normalizeApiBase(API_BASE) };
    try { sessionStorage.setItem(STATE_KEY, JSON.stringify(pending)); } catch {}
    pendingState = pending;
    set({ error: null });
    const u = new URL(SITE_BASE.replace(/\/+$/, '') + '/app/enroll');
    u.searchParams.set('capability', 'client');
    u.searchParams.set('state', state);
    if (shell === 'web') {
      u.searchParams.set('return_to', '/client/');
      location.assign(u.toString());
    } else {
      // The desktop client's own scheme (bromure:// is the macOS app's).
      u.searchParams.set('return_scheme', 'bromure-client');
      // So bromure.io's brief "Opening…" screen names the right app.
      const plat = electron?.platform;
      if (plat === 'win32' || plat === 'linux') u.searchParams.set('platform', plat === 'win32' ? 'windows' : 'linux');
      openExternal(u.toString());
    }
  },

  /** Complete a sign-in from the callback (deep link or `#enroll?…`).
   *  No-op unless `state` matches the in-flight sign-in. */
  async complete(raw: string) {
    const q = raw.slice(raw.indexOf('?') + 1);
    const p = new URLSearchParams(q);
    const code = p.get('code'), state = p.get('state');
    let pending = pendingState;
    try { pending = pending ?? JSON.parse(sessionStorage.getItem(STATE_KEY) ?? 'null'); } catch {}
    if (!code || !state || !pending || typeof pending !== 'object' || state !== pending.state) return;
    const cbApi = p.get('api');
    if (cbApi && normalizeApiBase(cbApi) !== pending.api) { set({ error: 'The sign-in came back from an unexpected server. Try again.' }); return; }
    const api = pending.api;
    pendingState = null;
    try { sessionStorage.removeItem(STATE_KEY); } catch {}
    set({ busy: true, error: null });
    try {
      const cp = new ControlPlane(api, http);
      // Hosted: the identity is an httpOnly cookie (never readable by script).
      // The enrollment key is kept (non-extractable, IndexedDB) and re-used, so
      // a re-enroll is the same device with a fresh credential.
      const prior = await idbGet<CryptoKeyPair>('device-identity').catch(() => undefined);
      const { record, key } = await cp.enroll(code, deviceName(), { cookie: shell === 'web', key: prior });
      await idbPut('device-identity', { privateKey: key.privateKey, publicKey: key.publicKey });
      await saveDeviceRecord(record);
      directoryEverLoaded = false; firstLoad401Retries = 0;
      set({ record, busy: false, servers: [], directoryLoaded: false });
      // The user's servers authorize this device's SSH key (no password).
      cp.uploadSSHKey(record.deviceToken, await publicKeyLine())
        .then(() => markAccepted(record), e => console.warn('ssh-key publish', e));
      account.loadDirectory();
    } catch (e: any) {
      set({ busy: false, error: describeEnrollError(e) });
    }
  },

  /** Retire this device on bromure.io, then forget it locally. The local
   *  credential is only dropped once bromure.io confirmed the revocation:
   *  otherwise it's kept, so signing out can be retried, and the failure is
   *  shown. Resolves to whether it signed out.
   *
   *  A credential bromure.io refuses for good (CredentialRefused) is NOT a
   *  confirmed revocation: it may only have expired (the hosted cookie lapses
   *  after 24 h idle), with the device and its SSH key still live (CWE-613).
   *  The first sign-out says so and keeps everything; a second one forgets
   *  the credential on this device only, keeping the device key, so signing
   *  in again re-attaches to the same device and can revoke it.
   *
   *  One sign-out at a time: a call while one is in flight shares its result
   *  (CWE-362), so a second click can't count as having seen the warning the
   *  first one is about to show. Only a sign-out started after the warning was
   *  shown forgets the credential. */
  signOut(): Promise<boolean> {
    signingOut ??= signOutOnce().finally(() => { signingOut = null; });
    return signingOut;
  },

  async loadDirectory(silent = false) {
    const rec = snap.record;
    if (!rec || DEMO) return;
    if (!silent) set({ directoryError: null });
    if (!snap.servers.length) set({ directoryLoading: true });
    try {
      const devices = await new ControlPlane(rec.apiBase, http).listDevices(rec.deviceToken);
      if (snap.record !== rec) return;
      // Our own row (you don't mirror yourself), revoked devices and Sidecar
      // Macs (they serve no mirror) are left out.
      set({ servers: devices.filter(d => !d.self && !d.revoked && d.capability !== 'agent-host'), directoryLoading: false, directoryLoaded: true });
      directoryEverLoaded = true; firstLoad401Retries = 0;
      markAccepted(rec);
    } catch (e: any) {
      set({ directoryLoading: false });
      if (snap.record !== rec) return;
      if (e?.status === 401 && directoryEverLoaded) {
        // Loaded before, so the credential is dead -- revoked, or only
        // expired (the hosted cookie lapses after 24 h idle): bromure.io
        // doesn't say which. The device key stays (only sign-out deletes
        // it), so signing in again re-attaches to the same device.
        await clearDeviceRecord().catch(() => {});
        set({ record: null, servers: [], directoryLoaded: false, directoryError: "bromure.io no longer accepts this device's sign-in — it expired or was revoked. Sign in again." });
      } else if (e?.status === 401) {
        // First load after sign-in: still propagating, or no servers yet.
        set({ servers: [] });
        if (firstLoad401Retries < 3) { firstLoad401Retries++; setTimeout(() => account.loadDirectory(true), 2000); }
      } else if (!silent) {
        set({ directoryError: "Couldn't load your servers." });
        setTimeout(() => account.loadDirectory(true), 2000);
      }
    }
  },

  /** The connect window polls the directory while it's open (12 s), so a
   *  server that stops heartbeating greys out within a cycle. */
  watch(): () => void {
    watchers++;
    if (snap.record) account.loadDirectory();
    startTimer();
    return () => { watchers = Math.max(0, watchers - 1); if (!watchers) stopTimer(); };
  },
};

/** A 404 on the SSH key means none is published. */
const gone = (e: any, ...codes: number[]) => codes.includes(e?.status);

/** Record that bromure.io accepted this device's credential (kept with it).
 *  Only for the current record: a late answer must not save one signed out. */
function markAccepted(rec: DeviceRecord) {
  if (rec.accepted || DEMO || snap.record !== rec) return;
  rec.accepted = true;
  saveDeviceRecord(rec).catch(() => {});
}

/** A sign-out call's 401 retried this many times, this far apart, before it's
 *  reported (the directory's first load allows the same). */
const REVOKE_401_RETRIES = 3;
let revoke401DelayMs = 2000;
/** Tests only. */
export function setRevoke401DelayForTests(ms: number) { revoke401DelayMs = ms; }

/** Enrollment propagates in seconds; past this, a credential bromure.io
 *  refuses isn't one it hasn't caught up with (AcceptedCredential in the
 *  macOS app). */
const PROPAGATION_WINDOW_MS = 10 * 60 * 1000;

/** Whether a 401 for this credential can only mean it's dead: bromure.io
 *  accepted it before, or it's older than propagation could explain -- a
 *  record saved before `accepted` existed may never be accepted again.
 *  Dead is NOT revoked: bromure.io answers the same 401 for a revoked device
 *  and for a credential that merely expired, so this never proves the device
 *  is gone (see CredentialRefused). */
export function refusalIsFinal(rec: DeviceRecord, now = Date.now()): boolean {
  if (rec.accepted) return true;
  const enrolled = Date.parse(rec.enrolledAt);
  return !Number.isFinite(enrolled) || now - enrolled > PROPAGATION_WINDOW_MS;
}

/** account.signOut's body; callers go through it (one at a time). */
async function signOutOnce(): Promise<boolean> {
  const rec = snap.record;
  // Decided now, not when bromure.io answers: the warning must have been
  // shown before this sign-out was asked for.
  const warned = !!rec && refusalShownFor === rec;
  let localOnly = false;
  if (rec && !DEMO) {
    set({ busy: true, error: null });
    try {
      await revokeOnServer(new ControlPlane(rec.apiBase, http), rec);
    } catch (e: any) {
      if (!(e instanceof CredentialRefused)) {
        set({ busy: false, error: `Couldn't sign out of bromure.io: ${e?.message ?? e}. This device is still registered there — check your connection and try again.` });
        return false;
      }
      if (!warned) {
        refusalShownFor = rec;
        set({ busy: false, error: REFUSED_MESSAGE });
        return false;
      }
      localOnly = true;
    }
    set({ busy: false });
  }
  refusalShownFor = null;
  stopTimer();
  await clearDeviceRecord().catch(() => {});
  if (!localOnly) await idbDelete('device-identity').catch(() => {});
  directoryEverLoaded = false; firstLoad401Retries = 0;
  try { sessionStorage.removeItem(CONNECT_KEY); } catch {}   // a pending Connect link was for that account
  set({ record: null, servers: [], directoryLoaded: false, directoryError: null, error: localOnly ? FORGOTTEN_MESSAGE : null });
  if (watchers) startTimer();
  return true;
}

let signingOut: Promise<boolean> | null = null;

/** bromure.io refuses this device's credential for good (refusalIsFinal).
 *  The device may be revoked -- or still live with an expired credential:
 *  nothing here confirms a revocation. */
class CredentialRefused extends Error {
  constructor() { super("bromure.io no longer accepts this device's credentials"); }
}

/** The record whose CredentialRefused sign-out was already explained: the
 *  next sign-out of it forgets it locally (account.signOut). */
let refusalShownFor: DeviceRecord | null = null;

const REFUSED_MESSAGE =
  "bromure.io no longer accepts this device's sign-in — it expired, or the device was revoked, and bromure.io doesn't say which, so this device may still be registered there. " +
  'Sign Out again to forget it on this device only. If it is still listed under your devices on bromure.io, revoke it there, or sign in again on this device and then sign out.';
const FORGOTTEN_MESSAGE =
  'Signed out on this device only. If bromure.io still lists it under your devices, revoke it there, or sign in again here and sign out.';

/** Run a sign-out call. A 401 never confirms a revocation (CWE-613). For a
 *  credential bromure.io refuses for good (refusalIsFinal) it throws
 *  CredentialRefused. For a fresh one it never accepted, the credential may
 *  not have propagated yet, so the 401 is retried and then reported. Either
 *  way the credential is kept, since it is the only one that can revoke a
 *  still-live device. */
async function revokeCall(rec: DeviceRecord, call: () => Promise<unknown>): Promise<void> {
  for (let attempt = 0; ; attempt++) {
    try { await call(); return; }
    catch (e) {
      if (!gone(e, 401)) throw e;
      if (refusalIsFinal(rec)) throw new CredentialRefused();
      if (attempt >= REVOKE_401_RETRIES) {
        throw new Error("it doesn't recognize this device's credentials yet, so the sign-out couldn't be confirmed");
      }
      await new Promise(r => setTimeout(r, revoke401DelayMs));
    }
  }
}

async function revokeOnServer(cp: ControlPlane, rec: DeviceRecord) {
  if (rec.delivery === 'cookie') {
    // Revokes the device and clears its cookies.
    await revokeCall(rec, () => cp.webLogout());
    return;
  }
  // The SSH key first: removing it needs the still-valid bearer.
  try { await revokeCall(rec, () => cp.removeSSHKey(rec.deviceToken)); }
  catch (e) { if (!gone(e, 404)) throw e; }
  await revokeCall(rec, () => cp.selfRevoke(rec.deviceToken));
}

interface PendingSignIn { state: string; api: string }
let pendingState: PendingSignIn | null = null;

function startTimer() {
  if (timer) return;
  timer = setInterval(() => account.loadDirectory(true), 12000);
}
function stopTimer() { if (timer) clearInterval(timer); timer = null; }

function deviceName(): string {
  const ua = navigator.userAgent;
  const os = /Windows/.test(ua) ? 'Windows' : /Mac OS X/.test(ua) ? 'Mac' : /Linux/.test(ua) ? 'Linux' : 'computer';
  if (electron) return `Bromure on ${os === 'computer' ? 'this computer' : os}`;
  const browser = /Edg\//.test(ua) ? 'Edge' : /Firefox\//.test(ua) ? 'Firefox' : /Chrome\//.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : 'Browser';
  return `${browser} on ${os}`;
}

/** P2PEnrollmentCoordinator.describe */
function describeEnrollError(e: any): string {
  const status = e?.status as number | undefined;
  if (status === 404) return 'This authorization is invalid or already used.';
  if (status === 410) return 'This authorization expired — sign in again.';
  if (status) return `Enrollment failed (HTTP ${status}).`;
  if (e?.name === 'NotSupportedError') return "Couldn't sign the enrollment challenge.";
  return `Couldn't reach bromure.io: ${e?.message ?? e}`;
}

const CONNECT_KEY = 'bromure.connect.device';
/** Fired when a link asks for a server (the chooser may already be up). */
export const CONNECT_EVENT = 'bromure:connect-request';
/** The server a `#connect?device=` link asked for, once (then forgotten). */
export function takeConnectRequest(): string | null {
  try { const d = sessionStorage.getItem(CONNECT_KEY); sessionStorage.removeItem(CONNECT_KEY); return d; } catch { return null; }
}
export function hasConnectRequest(): boolean {
  try { return !!sessionStorage.getItem(CONNECT_KEY); } catch { return false; }
}

// ── callbacks ────────────────────────────────────────────────────────────

if (typeof window !== 'undefined') {
  // Electron: bromure-client://enroll?code=…&api=…&state=…
  electron?.onDeepLink(url => { if (/^bromure-client:\/\/enroll/i.test(url)) account.complete(url); });
  // bromure.io/app's Connect button: /client/#connect?device=<install id>.
  // Stashed (it outlives a sign-in round trip) and cleared from the address
  // bar so a refresh doesn't connect again; the chooser acts on it once the
  // directory has loaded.
  const takeConnectLink = () => {
    if (!location.hash.startsWith('#connect?')) return false;
    const device = new URLSearchParams(location.hash.slice('#connect?'.length)).get('device') ?? '';
    history.replaceState(null, '', location.pathname + location.search);
    // An install id (a uuid); only matched against the directory, never used
    // in a URL or shown — a safe charset is all that's needed.
    if (/^[A-Za-z0-9-]{1,64}$/.test(device)) {
      try { sessionStorage.setItem(CONNECT_KEY, device); } catch {}
      window.dispatchEvent(new Event(CONNECT_EVENT));
    }
    window.dispatchEvent(new HashChangeEvent('hashchange'));
    return true;
  };
  takeConnectLink();
  window.addEventListener('hashchange', () => { takeConnectLink(); });
  // Hosted: the enroll page returns to /client/#enroll?…
  if (location.hash.startsWith('#enroll?')) {
    const h = location.hash;
    history.replaceState(null, '', location.pathname + location.search);
    account.complete(h);
  }
  account.load();
  // Hosted (cookie identity): a sliding 24 h idle TTL, extended while the page
  // is on screen — on load, when it becomes visible, and every 5 min while
  // visible. Hidden pages don't beat; a lapsed device gets a 401 → sign in again.
  const beat = () => {
    const rec = account.get().record;
    if (!rec || rec.delivery !== 'cookie' || document.visibilityState !== 'visible') return;
    new ControlPlane(rec.apiBase, http).heartbeat().catch(async (e: any) => {
      // Lapsed (24 h without a beat) or revoked: forget the credential but KEEP
      // the enrollment key — signing in again re-enrolls the same device.
      if (e?.status !== 401 || account.get().record !== rec) return;
      await clearDeviceRecord().catch(() => {});
      set({ record: null, servers: [], directoryLoaded: false, directoryError: 'Your bromure.io session for this browser expired. Sign in again.' });
    });
  };
  setTimeout(beat, 1500);
  document.addEventListener('visibilitychange', beat);
  setInterval(beat, 5 * 60 * 1000);
  // Dev/test runs only (a dev relay is configured): drive sign-in from scripts.
  if (new URLSearchParams(location.search).has('devRelay') || import.meta.env?.DEV) {
    // forgetCsrf: what a reload does to the in-memory CSRF token.
    (window as any).__bromure = { ...(window as any).__bromure, account, forgetCsrf: () => setCsrfToken(null) };
  }
}
