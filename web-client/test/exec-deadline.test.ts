// A relay leg that died under a live SSH connection answers neither the
// channel open nor the exec request. SSHConnection.exec() had no deadline and
// controlRequest armed its timeout only AFTER exec(), so a Chat view's poll
// awaited forever and sat on "Loading transcript…", never reaching
// "Couldn't load this conversation". Now exec() rejects on a deadline, a
// control request's timeout covers the open, and back-to-back stalls fail the
// connection so its owner reconnects.

import { describe, it, expect, vi, afterEach } from 'vitest';
import { SSHConnection, EXEC_TIMEOUT_MS } from '../src/core/ssh/client';
import { controlRequest, ControlError } from '../src/core/control/http';
import { Writer, Reader } from '../src/core/ssh/wire';

const OPEN = 90, CONFIRM = 91, SUCCESS = 99, CLOSE = 97, REQUEST = 98;

/** An SSHConnection past auth on a stream that never answers on its own.
 *  `sent` collects outgoing message types; `reply` plays the server. */
function stalledConnection() {
  const stream = { onData: (_: Uint8Array) => {}, onClose: (_?: Error) => {}, write: () => {}, close: () => {} };
  const conn = new (SSHConnection as any)(stream) as SSHConnection;
  const sent: number[] = [];
  (conn as any).sendPacket = (p: Uint8Array) => { sent.push(p[0]); };
  let closed: Error | undefined;
  conn.onClose = e => { closed = e; };
  const reply = (type: number, w: Writer) => (conn as any).handleChannel(type, new Reader(w.bytes()));
  return { conn, sent, reply, closed: () => closed };
}

afterEach(() => { vi.useRealTimers(); });

describe('SSHConnection.exec deadline', () => {
  it('rejects when the channel open is never answered, and closes a late confirmation', async () => {
    vi.useFakeTimers();
    const { conn, sent, reply } = stalledConnection();
    const p = conn.exec('bromure-fatclient/1 control', 1000);
    const caught = p.catch(e => e);
    await vi.advanceTimersByTimeAsync(1000);
    const err = await caught;
    expect(err.code).toBe('timeout');
    expect(sent).toEqual([OPEN]);
    // The server confirms after all: the abandoned channel is closed, not leaked.
    reply(CONFIRM, new Writer().byte(CONFIRM).u32(0).u32(7).u32(1 << 20).u32(32768));
    expect(sent).toEqual([OPEN, CLOSE]);
    expect(conn.isOpen).toBe(true);
  });

  it('rejects when the exec reply never comes, and closes the channel', async () => {
    vi.useFakeTimers();
    const { conn, sent, reply } = stalledConnection();
    const caught = conn.exec('bromure-fatclient/1 control', 1000).catch(e => e);
    reply(CONFIRM, new Writer().byte(CONFIRM).u32(0).u32(7).u32(1 << 20).u32(32768));
    await vi.advanceTimersByTimeAsync(0);
    expect(sent).toEqual([OPEN, REQUEST]);
    await vi.advanceTimersByTimeAsync(1000);
    expect((await caught).code).toBe('timeout');
    expect(sent).toEqual([OPEN, REQUEST, CLOSE]);
  });

  it('an answered exec resolves as before', async () => {
    const { conn, reply } = stalledConnection();
    const p = conn.exec('x', 1000);
    reply(CONFIRM, new Writer().byte(CONFIRM).u32(0).u32(7).u32(1 << 20).u32(32768));
    await Promise.resolve(); await Promise.resolve();
    reply(SUCCESS, new Writer().byte(SUCCESS).u32(0));
    const ch = await p;
    expect(ch.remoteId).toBe(7);
  });

  it('two stalls in a row fail the connection (so its owner reconnects)', async () => {
    vi.useFakeTimers();
    const { conn, closed } = stalledConnection();
    const a = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000);
    await a;
    expect(conn.isOpen).toBe(true);
    const b = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000);
    await b;
    expect(conn.isOpen).toBe(false);
    expect(closed()?.message).toMatch(/stalled/);
  });
});

describe('controlRequest over a stalled open', () => {
  it('times out within its own timeoutMs instead of hanging', async () => {
    vi.useFakeTimers();
    const { conn } = stalledConnection();
    const caught = controlRequest(conn, 'POST', '/vms/W/exec', { timeoutMs: 5000 }).catch(e => e);
    await vi.advanceTimersByTimeAsync(5000);
    const err = await caught;
    expect(err).toBeInstanceOf(ControlError);
    expect(err.message).toMatch(/timed out: POST \/vms\/W\/exec/);
  });

  it('never waits past the exec deadline for the open, even with a long request timeout', async () => {
    vi.useFakeTimers();
    const { conn } = stalledConnection();
    const caught = controlRequest(conn, 'GET', '/state', { timeoutMs: 120_000 }).catch(e => e);
    await vi.advanceTimersByTimeAsync(EXEC_TIMEOUT_MS);
    expect(await caught).toBeInstanceOf(ControlError);
  });
});
