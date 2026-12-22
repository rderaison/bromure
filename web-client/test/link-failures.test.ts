import { describe, it, expect, vi, afterEach } from 'vitest';
import { RemoteHost } from '../src/core/remote/host';
import { SSHError } from '../src/core/ssh/client';
import { controlRequest } from '../src/core/control/http';
import { fromUtf8, utf8 } from '../src/core/ssh/wire';

/** A connection whose every exec answers `bytes`, then closes. No push
 *  stream there (an older server): the mirror polls. */
const answering = (bytes: () => string): any => ({
  isOpen: true, close() {},
  async exec() {
    let asked = '';
    const ch: any = {
      close() {}, write(b: Uint8Array) { asked = fromUtf8(b); },
      resume() { queueMicrotask(() => { ch.onData(utf8(asked.includes('/subscribe') ? 'HTTP/1.1 404 No\r\n\r\n' : bytes())); ch.onClose(); }); },
    };
    return ch;
  },
});
const http = (body: string, length = body.length) => `HTTP/1.1 200 OK\r\nContent-Length: ${length}\r\n\r\n${body}`;
const cb: any = { clientKey: async () => ({}), publicKeyLine: async () => '', confirmHostKey: async () => true, hostKeyChanged: async () => false, pin() {} };

describe('a /state cut short', () => {
  const whole = JSON.stringify({ workspaces: [{ id: 'w1' }], agentSessions: [] });
  it('is an error, not an empty answer', async () => {
    await expect(controlRequest(answering(() => http(whole.slice(0, 20), whole.length)), 'GET', '/state')).rejects.toThrow('connection lost');
    expect((await controlRequest(answering(() => http(whole)), 'GET', '/state')).json.workspaces).toHaveLength(1);
  });
  it('leaves the mirror as it was, as does a list its host never made', async () => {
    let body = http(whole);
    const h: any = new RemoteHost({ id: 'h', name: 'h', username: 'u', dial: async () => { throw new Error('no'); } }, cb);
    h.conn = answering(() => body);
    await h.pollOnce();
    for (body of [http(whole.slice(0, 20), whole.length), http(''), http('{}'), http('{"workspaces":[],"workspacesListed":false}')]) {
      await h.pollOnce();
      expect(h.state.workspaces).toHaveLength(1);
    }
    // The last workspace deleted: that one is real.
    body = http('{"workspaces":[],"workspacesListed":true}');
    await h.pollOnce();
    expect(h.state.workspaces).toEqual([]);
  });
});

describe('a refused key', () => {
  afterEach(() => { vi.useRealTimers(); });
  for (const code of ['auth', 'hostkey'] as const) it(`stays failed (${code}), until the user tries again`, async () => {
    vi.useFakeTimers();
    let answer: Error = new SSHError('refused', code), dials = 0;
    const h: any = new RemoteHost({ id: 'h', name: 'h', username: 'u', dial: async () => { dials++; throw answer; } }, cb);
    // Connected, its feed running; then the link drops for good.
    h.conn = answering(() => http('{"workspaces":[]}'));
    h.connectedAt = 1;
    h.startStateFeed();
    await vi.advanceTimersByTimeAsync(1000);
    h.conn = null;
    h.scheduleReconnect();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(h.status).toBe('failed');
    expect(dials).toBe(1);
    await expect(h.request('GET', '/health')).rejects.toThrow('refused');
    expect(dials).toBe(1);
    // Try Again: the server is only unreachable now, so it keeps trying.
    answer = new Error('offline');
    h.retry();
    await vi.advanceTimersByTimeAsync(10_000);
    expect(dials).toBeGreaterThan(2);
    expect(h.status).not.toBe('failed');
    h.stop();
  });
});
