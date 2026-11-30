import { describe, it, expect } from 'vitest';
import { deviceKeyGetter, type DeviceKeyStore } from '../src/core/ssh/keys';

// Regression (CWE-362): "Concurrent first uses can persist a different SSH
// key than the one published". deviceSSHKey() read IndexedDB, generated a
// key, then wrote it — two first uses at once (the enrollment publishing
// publicKeyLine() while a host connection asked too) each made a key, and
// the one published wasn't the one kept: the servers refused the device.

type K = { privateKey: CryptoKey; publicRaw: Uint8Array };
const key = (n: number): K => ({ privateKey: { n } as unknown as CryptoKey, publicRaw: new Uint8Array([n]) });

/** One IndexedDB store, shared by every "tab" built on it: get and
 *  putIfAbsent behave as the real ones do (putIfAbsent is one transaction). */
function backing() {
  let stored: K | undefined;
  let made = 0;
  const tick = () => new Promise(r => setTimeout(r, 0));
  const tab = (): DeviceKeyStore => ({
    get: async () => { await tick(); return stored; },
    putIfAbsent: async k => { await tick(); return (stored ??= k); },
    generate: async () => { await tick(); return key(++made); },
  });
  return { tab, stored: () => stored, made: () => made };
}

describe('deviceSSHKey', () => {
  it('concurrent first uses in a tab make one key, and all get the one stored', async () => {
    const b = backing();
    const get = deviceKeyGetter(b.tab());
    const all = await Promise.all([get(), get(), get()]);
    expect(b.made()).toBe(1);
    for (const k of all) expect(k.publicRaw).toEqual(b.stored()!.publicRaw);
  });

  it('two tabs racing their first use both end up with the one key stored', async () => {
    const b = backing();
    const [a, c] = await Promise.all([deviceKeyGetter(b.tab())(), deviceKeyGetter(b.tab())()]);
    // Each tab may have made one, but only one was kept — and both use it.
    expect(a.publicRaw).toEqual(b.stored()!.publicRaw);
    expect(c.publicRaw).toEqual(b.stored()!.publicRaw);
  });

  it('a stored key is used as is; nothing is made', async () => {
    const b = backing();
    await deviceKeyGetter(b.tab())();
    const first = b.stored();
    const again = await deviceKeyGetter(b.tab())();
    expect(again.publicRaw).toEqual(first!.publicRaw);
    expect(b.made()).toBe(1);
  });

  it('a failed first use is tried again on the next', async () => {
    let fail = true;
    const b = backing();
    const store = b.tab();
    const get = deviceKeyGetter({ ...store, generate: async () => { if (fail) throw new Error('no crypto'); return store.generate(); } });
    await expect(get()).rejects.toThrow('no crypto');
    fail = false;
    expect((await get()).publicRaw).toEqual(b.stored()!.publicRaw);
  });
});
