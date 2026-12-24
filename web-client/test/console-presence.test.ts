import { describe, it, expect, vi } from 'vitest';

// The server asks its questions (a workspace's start question, a network
// consent, the wipe of a compromised workspace) only while a client stamps
// its /state reads with its user's idle time; unstamped, they were answered
// "later" at once and never reached the prompt cards.

const sent: { method: string; path: string; headers?: Record<string, string> }[] = [];
vi.mock('../src/core/control/http', async orig => ({
  ...(await orig() as any),
  controlRequest: async (_c: unknown, method: string, path: string, opts: any) => {
    sent.push({ method, path, headers: opts?.headers });
    return { status: 200, json: { workspaces: [] }, raw: new Uint8Array(), headers: {} };
  },
}));

import { RemoteHost } from '../src/core/remote/host';
import { consoleIdleMs, noteActive, CONSOLE_IDLE_HEADER } from '../src/core/remote/presence';

describe('console presence', () => {
  it('is 0 while the window has the focus, else the time since the last action', () => {
    expect(consoleIdleMs(1000, true)).toBe(0);
    expect(consoleIdleMs(4000, false)).toBe(3000);
    noteActive(10_000);
    expect(consoleIdleMs(12_500, false)).toBe(2500);
  });

  it('every GET /state carries it', async () => {
    const h = new RemoteHost({ id: 't', name: 't' } as any, {} as any);
    (h as any).conn = { isOpen: true };
    await (h as any).pollOnce();
    const s = sent.find(r => r.method === 'GET' && r.path === '/state');
    expect(s?.headers?.[CONSOLE_IDLE_HEADER]).toMatch(/^\d+$/);
  });
});
