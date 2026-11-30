import { describe, it, expect, beforeAll } from 'vitest';

// Regression (CWE-362): "Concurrent trust prompts strand an SSH connection".
// hostTrust kept ONE pending prompt: a second connection's host-key or
// password prompt replaced the first's without answering it, and the first
// connect waited forever with nothing on screen to finish or cancel it.

let hostTrust: typeof import('../src/app/trust').hostTrust;

beforeAll(async () => {
  // trust.tsx reads these at load (dev hooks); node has neither.
  (globalThis as any).location ??= { search: '' };
  (globalThis as any).window ??= {};
  ({ hostTrust } = await import('../src/app/trust'));
});

const host = (id: string) => ({ id, name: id, username: 'u', dial: () => Promise.reject(new Error('no')) });
const info = { blob: new Uint8Array(), fingerprint: 'SHA256:x' };

describe('hostTrust', () => {
  it('a second prompt waits its turn; the first is still there to answer', async () => {
    const a = hostTrust.confirm(info, host('a'), {});
    const b = hostTrust.password(host('b'), 1, {});
    expect(hostTrust.pending().map(p => p.host.id)).toEqual(['a', 'b']);
    expect(hostTrust.current()?.host.id).toBe('a');
    hostTrust.current()!.resolve(true as never);
    expect(await a).toBe(true);
    expect(hostTrust.current()?.host.id).toBe('b');
    const pb = hostTrust.current()!;
    if (pb.kind === 'password') pb.resolve('pw');
    expect(await b).toBe('pw');
    expect(hostTrust.pending()).toEqual([]);
  });

  it('a later prompt can be answered first (another window handles its host)', async () => {
    const a = hostTrust.changed(info, host('a'), {});
    const b = hostTrust.confirm(info, host('b'), {});
    hostTrust.pending().find(p => p.host.id === 'b')!.resolve(false as never);
    expect(await b).toBe(false);
    expect(hostTrust.pending().map(p => p.host.id)).toEqual(['a']);
    hostTrust.current()!.resolve(true as never);
    expect(await a).toBe(true);
  });

  it('a connection that stops answers its own prompts with no, and leaves the others', async () => {
    const mine = {}, theirs = {};
    const k = hostTrust.confirm(info, host('a'), mine);
    const pw = hostTrust.password(host('a'), 2, mine);
    const other = hostTrust.confirm(info, host('a'), theirs);   // a new connection to the same host
    hostTrust.cancel(mine);
    expect(await k).toBe(false);
    expect(await pw).toBe(null);
    expect(hostTrust.pending().length).toBe(1);
    hostTrust.current()!.resolve(true as never);
    expect(await other).toBe(true);
  });

  it('a prompt is answered once: a second answer changes nothing', async () => {
    const a = hostTrust.confirm(info, host('a'), {});
    const p = hostTrust.current()!;
    p.resolve(true as never);
    p.resolve(false as never);
    expect(await a).toBe(true);
    expect(hostTrust.pending()).toEqual([]);
  });
});
