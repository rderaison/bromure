// RemoteHost.request: a read whose connection was lost before any answer is
// asked once more on a new connection; nothing that changes state is sent
// twice, and a slow or refused read isn't retried.

import { describe, it, expect, vi, beforeEach } from 'vitest';

const calls: { conn: unknown; method: string; path: string }[] = [];
let script: (() => Promise<any>)[] = [];
vi.mock('../src/core/control/http', async orig => {
  const real: any = await orig();
  return { ...real, controlRequest: vi.fn(async (conn: unknown, method: string, path: string) => { calls.push({ conn, method, path }); return script.shift()!(); }) };
});
const { RemoteHost } = await import('../src/core/remote/host');
const { ControlError } = await import('../src/core/control/http');

const ok = () => Promise.resolve({ status: 200, json: { fine: true }, raw: new Uint8Array(), headers: {} });
const lost = () => Promise.reject(new ControlError('connection lost: x', 0, true));

function host() {
  const h: any = new RemoteHost({ id: 'h', name: 'ark', username: 'u', dial: () => Promise.reject(new Error('no')) } as any, {} as any);
  let n = 0;
  h.ensureConnection = vi.fn(async () => ({ id: ++n }));
  return h;
}

beforeEach(() => { calls.length = 0; script = []; });

describe('a read on a lost connection', () => {
  it('is asked once more, on a new connection', async () => {
    const h = host();
    script = [lost, ok];
    expect(await h.request('GET', '/preferences')).toEqual({ fine: true });
    expect(calls.map(c => (c.conn as any).id)).toEqual([1, 2]);
  });

  it('only once', async () => {
    const h = host();
    script = [lost, lost];
    await expect(h.request('GET', '/preferences')).rejects.toMatchObject({ lost: true });
    expect(calls).toHaveLength(2);
  });

  it('nothing that changes state is sent twice', async () => {
    for (const method of ['POST', 'PUT', 'DELETE']) {
      const h = host(); calls.length = 0;
      script = [lost, ok];
      await expect(h.request(method, '/preferences', {})).rejects.toMatchObject({ lost: true });
      expect(calls).toHaveLength(1);
    }
  });

  it('a timeout or an error answer is not retried', async () => {
    const h = host();
    script = [() => Promise.reject(new ControlError('request timed out: GET /x'))];
    await expect(h.request('GET', '/x')).rejects.toThrow('timed out');
    script = [() => Promise.resolve({ status: 500, json: { error: 'boom' }, raw: new Uint8Array(), headers: {} })];
    await expect(h.request('GET', '/x')).rejects.toThrow('boom');
    expect(calls).toHaveLength(2);
  });
});
