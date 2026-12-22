import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { ChatModel } from '../src/features/stage/chat/model';

// A message the server held (a dialog was up) said "answer the card first",
// then was never typed.

beforeEach(() => { vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); });

let n = 0;
function rig(answers: (string | Error)[]) {
  const id = 'held-' + ++n;
  const typed: string[] = [];
  const session: any = { id, profileID: 'ws1', tool: 'claude', windowIndex: 1 };
  const tab: any = { index: 1, agentStatus: 'idle' };
  const host: any = {
    target: { id: 'h' }, status: 'connected',
    state: { vms: [{ id: 'ws1', tabs: [tab] }], agentSessions: [session] },
    async request(_m: string, path: string, body: any) {
      if (!path.endsWith('/type')) return {};
      typed.push(body.text);
      const a = answers.shift() ?? 'BROMURE_TYPE_OK';
      if (a instanceof Error) throw a;
      return { typeRoute: true, output: a };
    },
    async guestExec() { return ''; },
  };
  const model = () => new ChatModel(host, id, 'live', () => session);
  return { model, typed, tab, host, session };
}
const HELD = 'BROMURE_TYPE_HELD';

describe('a held message', () => {
  it('is typed once the agent has been idle a moment, and only once', async () => {
    const r = rig([HELD]);
    const m = r.model(); m.start();
    await m.send('do it', []);
    expect(m.get().held).toMatchObject([{ text: 'do it', held: true, awaitingAnswer: true }]);
    r.session.awaitingAnswer = true;
    await vi.advanceTimersByTimeAsync(20_000);
    expect(r.typed).toEqual(['do it']);
    r.session.awaitingAnswer = false; r.tab.agentStatus = 'working';
    await vi.advanceTimersByTimeAsync(20_000);
    expect(r.typed).toEqual(['do it']);
    r.tab.agentStatus = 'idle';
    await vi.advanceTimersByTimeAsync(2_000);
    expect(r.typed).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(4_000);
    expect(r.typed).toEqual(['do it', 'do it']);
    expect(m.get().held).toMatchObject([{ held: false, handedOver: true }]);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(r.typed).toHaveLength(2);
    m.stop();
  });

  it('is typed with its chat off screen, and its row is there on return', async () => {
    const r = rig([HELD, 'nothing the guard says']);
    const m = r.model(); m.start();
    await m.send('later', []);
    m.stop();
    expect(r.model().get().held).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(10_000);
    expect(r.typed).toHaveLength(2);
    const back = r.model(); back.start();
    expect(back.get().held[0].failure).toMatch(/^Not sent/);
    back.stop();
  });

  it('whose answer was lost is never typed again: the row says so', async () => {
    const r = rig([HELD, new Error('timed out')]);
    const m = r.model(); m.start();
    await m.send('pay the invoice', []);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(r.typed).toHaveLength(2);
    expect(m.get().held[0].failure).toMatch(/may have arrived/);
    m.stop();
  });

  it('waits for the link, and goes in order, one a turn', async () => {
    const r = rig([HELD, HELD]);
    const m = r.model(); m.start();
    await m.send('one', []);
    await m.send('two', []);
    r.host.status = 'reconnecting';
    await vi.advanceTimersByTimeAsync(30_000);
    expect(r.typed).toEqual(['one', 'two']);
    r.host.status = 'connected';
    await vi.advanceTimersByTimeAsync(5_000);
    expect(r.typed).toEqual(['one', 'two', 'one']);
    r.tab.agentStatus = 'working';
    await vi.advanceTimersByTimeAsync(10_000);
    expect(r.typed).toHaveLength(3);
    r.tab.agentStatus = 'idle';
    await vi.advanceTimersByTimeAsync(5_000);
    expect(r.typed).toEqual(['one', 'two', 'one', 'two']);
    m.stop();
  });
});
