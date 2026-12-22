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

const OPEN = 90, CONFIRM = 91, OPEN_FAILURE = 92, SUCCESS = 99, CLOSE = 97, REQUEST = 98;

/** An SSHConnection past auth on a stream that never answers on its own.
 *  `sent` collects outgoing message types; `reply` plays the server. */
function stalledConnection() {
  const stream = { onData: (_: Uint8Array) => {}, onClose: (_?: Error) => {}, write: () => {}, close: () => {} };
  const conn = new (SSHConnection as any)(stream) as SSHConnection;
  const sent: number[] = [];
  const packets: Uint8Array[] = [];
  (conn as any).sendPacket = (p: Uint8Array) => { sent.push(p[0]); packets.push(p); };
  let closed: Error | undefined;
  conn.onClose = e => { closed = e; };
  const reply = (type: number, w: Writer) => (conn as any).handleChannel(type, new Reader(w.bytes()));
  const retained = () => ({ channels: (conn as any).channels.size as number, tombstones: (conn as any).abandonedOpens.size as number });
  return { conn, sent, packets, reply, retained, closed: () => closed };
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

// Polls during an upload on a slow uplink queue behind it: their opens time
// out though the link works. Counted as stalls, two (or eight abandoned
// opens) failed the connection and the upload with it.
describe('a busy link is not a stalled one', () => {
  const uploading = (conn: SSHConnection) => {
    const ch: any = { closed: false, unacked: 2 << 20, close() {}, onClose() {}, onEOF() {}, deliverEOF() {} };
    (conn as any).channels.set(999, ch);
    return ch;
  };

  it('exec timeouts behind an upload still in flight never fail the connection', async () => {
    vi.useFakeTimers();
    const { conn } = stalledConnection();
    uploading(conn);
    for (let i = 0; i < 12; i++) {
      const p = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(1000);
      expect((await p).code).toBe('timeout');
    }
    expect(conn.isOpen).toBe(true);
  });

  it('nor do they while bytes keep coming in', async () => {
    vi.useFakeTimers();
    const { conn } = stalledConnection();
    for (let i = 0; i < 3; i++) {
      const p = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(500);
      (conn as any).received++;
      await vi.advanceTimersByTimeAsync(500);
      await p;
    }
    expect(conn.isOpen).toBe(true);
  });

  it("opens given up on while busy don't count toward the unanswered-open cap afterwards", async () => {
    vi.useFakeTimers();
    const { conn } = stalledConnection();
    const up = uploading(conn);
    for (let i = 0; i < 10; i++) {
      const p = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(1000); await p;
    }
    expect((conn as any).abandonedOpens.size).toBe(10);
    up.unacked = 0;
    // One hitch on an idle link is not two: the connection stays.
    const p = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000); await p;
    expect(conn.isOpen).toBe(true);
  });

  it('once the upload has gone, two stalls fail it as before', async () => {
    vi.useFakeTimers();
    const { conn, closed } = stalledConnection();
    const up = uploading(conn);
    const a = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000); await a;
    up.unacked = 0;
    for (let i = 0; i < 2; i++) {
      const p = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(1000); await p;
    }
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

// A timed-out open used to stay in `channels` until a confirmation or failure
// the dead leg may never send; answered /state polls reset the stall count,
// so the connection lived on and the abandoned channels piled up.
describe('a timed-out open is not retained', () => {
  const confirm = (local: number, remote: number) =>
    new Writer().byte(CONFIRM).u32(local).u32(remote).u32(1 << 20).u32(32768);

  it('leaves no channel behind, only an id a late confirmation clears', async () => {
    vi.useFakeTimers();
    const { conn, packets, reply, retained } = stalledConnection();
    const caught = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000);
    await caught;
    expect(retained()).toEqual({ channels: 0, tombstones: 1 });
    reply(CONFIRM, confirm(0, 42));
    expect(retained()).toEqual({ channels: 0, tombstones: 0 });
    // The CLOSE names the server's channel id.
    const close = packets[packets.length - 1];
    expect(close[0]).toBe(CLOSE);
    expect(new DataView(close.buffer, close.byteOffset + 1, 4).getUint32(0)).toBe(42);
  });

  it('a late open failure clears the id too', async () => {
    vi.useFakeTimers();
    const { conn, reply, retained } = stalledConnection();
    const caught = conn.exec('x', 1000).catch(e => e);
    await vi.advanceTimersByTimeAsync(1000);
    await caught;
    reply(OPEN_FAILURE, new Writer().byte(OPEN_FAILURE).u32(0).u32(2).string('gone').string(''));
    expect(retained()).toEqual({ channels: 0, tombstones: 0 });
  });

  it('stalls between answered execs don\'t accumulate channels', async () => {
    vi.useFakeTimers();
    const { conn, reply, retained } = stalledConnection();
    for (let i = 0; i < 5; i++) {
      const stalled = conn.exec('x', 1000).catch(e => e);       // id 2i: never answered
      await vi.advanceTimersByTimeAsync(1000);
      await stalled;
      const ok = conn.exec('x', 1000);                          // id 2i+1: answered
      reply(CONFIRM, confirm(2 * i + 1, 100 + i));
      await vi.advanceTimersByTimeAsync(0);
      reply(SUCCESS, new Writer().byte(SUCCESS).u32(2 * i + 1));
      (await ok).close();
    }
    expect(conn.isOpen).toBe(true);
    expect(retained()).toEqual({ channels: 0, tombstones: 5 });
  });

  // Answered execs reset the stall count, so ids of opens the server never
  // answers would pile up for the connection's whole life: past a bound, the
  // connection is retired instead (and its owner reconnects).
  it('ids of unanswered opens are bounded: the connection is retired at 8', async () => {
    vi.useFakeTimers();
    const { conn, reply, retained, closed } = stalledConnection();
    let max = 0, stalls = 0;
    for (let i = 0; i < 20 && conn.isOpen; i++) {
      const stalled = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(1000);
      await stalled;
      stalls++;
      max = Math.max(max, retained().tombstones);
      if (!conn.isOpen) break;
      const ok = conn.exec('x', 1000);
      reply(CONFIRM, confirm(2 * i + 1, 100 + i));
      await vi.advanceTimersByTimeAsync(0);
      reply(SUCCESS, new Writer().byte(SUCCESS).u32(2 * i + 1));
      (await ok).close();
      expect(conn.isOpen).toBe(true);
    }
    // The 8th unanswered open retires the connection (and clears the ids):
    // never more than 7 are held.
    expect(stalls).toBe(8);
    expect(max).toBe(7);
    expect(conn.isOpen).toBe(false);
    expect(closed()?.message).toMatch(/stalled/);
    expect(retained()).toEqual({ channels: 0, tombstones: 0 });
  });

  it('the connection failing clears the ids', async () => {
    vi.useFakeTimers();
    const { conn, retained } = stalledConnection();
    for (let i = 0; i < 2; i++) {
      const c = conn.exec('x', 1000).catch(e => e);
      await vi.advanceTimersByTimeAsync(1000);
      await c;
    }
    expect(conn.isOpen).toBe(false);
    expect(retained()).toEqual({ channels: 0, tombstones: 0 });
  });
});
