// The client's SSH identity: an Ed25519 key generated with WebCrypto.
// In the app it's created NON-extractable and persisted as a CryptoKey in
// IndexedDB (structured clone), so script on the page can sign with it but
// can't read the private bytes out. Tests use an extractable JWK.

import type { ClientKey } from './client';
import { ed25519Blob, fingerprintOf } from './client';
import { toBase64 } from './wire';

export async function generateClientKey(extractable = false): Promise<ClientKey & { publicKey: CryptoKey }> {
  const kp = await crypto.subtle.generateKey({ name: 'Ed25519' } as any, extractable, ['sign', 'verify']) as CryptoKeyPair;
  const publicRaw = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
  return { privateKey: kp.privateKey, publicKey: kp.publicKey, publicRaw };
}

export function openSSHPublicLine(publicRaw: Uint8Array, comment = 'bromure-web'): string {
  return `ssh-ed25519 ${toBase64(ed25519Blob(publicRaw))} ${comment}`;
}

export async function keyFingerprint(publicRaw: Uint8Array): Promise<string> {
  return fingerprintOf(ed25519Blob(publicRaw));
}

export async function importJWKKey(jwk: JsonWebKey): Promise<ClientKey> {
  const privateKey = await crypto.subtle.importKey('jwk', jwk, { name: 'Ed25519' } as any, false, ['sign']);
  const x = jwk.x!.replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(x + '='.repeat((4 - x.length % 4) % 4));
  const publicRaw = Uint8Array.from(bin, c => c.charCodeAt(0));
  return { privateKey, publicRaw };
}

// ── IndexedDB persistence ────────────────────────────────────────────────

const DB = 'bromure-client';
const STORE = 'keys';

function idb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(STORE);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

export async function idbGet<T>(key: string): Promise<T | undefined> {
  const db = await idb();
  return new Promise((resolve, reject) => {
    const r = db.transaction(STORE).objectStore(STORE).get(key);
    r.onsuccess = () => resolve(r.result as T | undefined);
    r.onerror = () => reject(r.error);
  });
}

export async function idbPut(key: string, value: unknown): Promise<void> {
  const db = await idb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, 'readwrite');
    tx.objectStore(STORE).put(value, key);
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

/** Store `value` under `key` unless something is there already, in ONE
 *  readwrite transaction — IndexedDB runs those one at a time per store,
 *  across tabs too — and resolve to what's stored now: ours, or the one
 *  that got there first. */
export async function idbPutIfAbsent<T>(key: string, value: T): Promise<T> {
  const db = await idb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, 'readwrite');
    const store = tx.objectStore(STORE);
    let stored: T = value;
    const r = store.get(key);
    r.onsuccess = () => {
      if (r.result !== undefined) stored = r.result as T;
      else store.put(value, key);
    };
    tx.oncomplete = () => resolve(stored);
    tx.onerror = () => reject(tx.error);
    tx.onabort = () => reject(tx.error);
  });
}

export async function idbDelete(key: string): Promise<void> {
  const db = await idb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, 'readwrite');
    tx.objectStore(STORE).delete(key);
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

type StoredKey = { privateKey: CryptoKey; publicRaw: Uint8Array };

/** How the device key is kept (IndexedDB in the app; a fake in tests). */
export interface DeviceKeyStore {
  get(): Promise<StoredKey | undefined>;
  /** Store it unless one is there; resolves to the one stored. Atomic. */
  putIfAbsent(k: StoredKey): Promise<StoredKey>;
  generate(): Promise<StoredKey>;
}

/** This device's persistent SSH identity, created on first use — once.
 *  Two first uses at once (the enrollment publishing `publicKeyLine()` while
 *  a host connection or the key sheet asks too) each read no key, made one,
 *  and wrote it: one caller published key A while key B was saved, and the
 *  servers then refused the device (Finding CWE-362, "Concurrent first uses
 *  can persist a different SSH key than the one published"). Now callers in
 *  a tab share one first use, and a key made is stored only if none is —
 *  in one transaction, so another tab's first use can't overwrite it — and
 *  every caller gets the key that was stored. */
export function deviceKeyGetter(store: DeviceKeyStore): () => Promise<ClientKey> {
  let inFlight: Promise<ClientKey> | null = null;
  const load = async (): Promise<ClientKey> => {
    const existing = await store.get();
    if (existing) return { privateKey: existing.privateKey, publicRaw: existing.publicRaw };
    const made = await store.generate();
    const won = await store.putIfAbsent({ privateKey: made.privateKey, publicRaw: made.publicRaw });
    return { privateKey: won.privateKey, publicRaw: won.publicRaw };
  };
  return () => {
    // A failure isn't kept: the next use tries again.
    inFlight ??= load().catch(e => { inFlight = null; throw e; });
    return inFlight;
  };
}

const KEY = 'ssh-ed25519';

/** This device's persistent SSH identity (created on first use). */
export const deviceSSHKey = deviceKeyGetter({
  get: () => idbGet<StoredKey>(KEY),
  putIfAbsent: k => idbPutIfAbsent(KEY, k),
  generate: async () => { const k = await generateClientKey(false); return { privateKey: k.privateKey, publicRaw: k.publicRaw }; },
});
