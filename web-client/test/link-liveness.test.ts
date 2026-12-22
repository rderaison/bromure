// A connection that died without either end noticing (sleep, a network
// change, a NAT that forgot it) held every request to its full timeout:
// remote Preferences sat on "Loading…" for 20 s, then failed, and the host
// still said connected. A request that hears nothing for a few seconds now
// asks the server whether it's there (an SSH reply, not the handler's); no
// reply drops the connection, and a read is asked once more on a new one.

import { describe, it, expect, vi, afterEach } from 'vitest';
import { SSHConnection, SSHChannel, PROBE_TIMEOUT_MS } from '../src/core/ssh/client';
import { controlRequest, ControlError, LIVENESS_MS, lostConnection } from '../src/core/control/http';
import { Writer, Reader } from '../src/core/ssh/wire';

const GLOBAL = 80, OK = 81, NO = 82, OPEN = 90, CONFIRM = 91, SUCCESS = 99, DATA = 94;

function liveConnection() {
  const stream = { onData: (_: Uint8Array) => {}, onClose: (_?: Error) => {}, write: () => {}, close: () => {} };
  const conn = new (SSHConnection as any)(stream) as SSHConnection;
  (conn as any).authenticated = true;
  const sent: number[] = [];
  (conn as any).sendPacket = (p: Uint8Array) => { sent.push(p[0]); };
  let closed: any;
  conn.onClose = e => { closed = e; };
  const dispatch = (b: Uint8Array) => (conn as any).dispatch(b);
  const channel = (type: number, w: Writer) => (conn as any).handleChannel(type, new Reader(w.bytes()));
  return { conn, sent, dispatch, channel, closed: () => closed };
}

afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

describe('SSHConnection.probe', () => {
  it('a global request that wants a reply; either reply means alive', async () => {
    const { conn, sent, dispatch } = liveConnection();
    const a = conn.probe(1000);
    expect(sent).toEqual([GLOBAL]);
    dispatch(new Uint8Array([NO]));            // a server that doesn't know keepalive@ still answers
    expect(await a).toBe(true);
    const b = conn.probe(1000);
    dispatch(new Uint8Array([OK]));
    expect(await b).toBe(true);
  });

  it('no reply in time is dead; a late reply still lines up with its own probe', async () => {
    vi.useFakeTimers();
    const { conn, dispatch } = liveConnection();
    const a = conn.probe(1000);
    await vi.advanceTimersByTimeAsync(1000);
    expect(await a).toBe(false);
    const b = conn.probe(1000);
    dispatch(new Uint8Array([OK]));             // a's reply, late
    let settled = false; b.then(() => { settled = true; });
    await vi.advanceTimersByTimeAsync(0);
    expect(settled).toBe(false);
    dispatch(new Uint8Array([OK]));             // b's
    expect(await b).toBe(true);
  });

  it('anything received meanwhile is a sign of life: a reply queued behind a download', async () => {
    vi.useFakeTimers();
    const { conn } = liveConnection();
    const a = conn.probe(1000);
    (conn as any).versionDone = true;
    (conn as any).drainPackets = async () => {};
    await vi.advanceTimersByTimeAsync(500);
    (conn as any).onBytes(new Uint8Array(64));
    await vi.advanceTimersByTimeAsync(500);
    expect(await a).toBe(true);
  });

  it('behind an upload it waits for what is still in flight to go out, at 256 kbit/s, and no longer once it has', async () => {
    vi.useFakeTimers();
    const { conn, channel } = liveConnection();
    // An upload's channel: 320 KB written, none of it credited back yet
    // (10 s of a slow uplink, ahead of anything sent now).
    const ch = new SSHChannel(conn, 0);
    (conn as any).channels.set(0, ch);
    ch.remoteId = 7; ch.remoteWindow = 8 << 20;
    ch.write(new Uint8Array(320_000));
    expect(conn.inFlightBytes()).toBe(320_000);
    let a: boolean | null = null;
    conn.probe(1000).then(ok => { a = ok; });
    await vi.advanceTimersByTimeAsync(10_900);
    expect(a).toBeNull();
    await vi.advanceTimersByTimeAsync(200);
    expect(a).toBe(false);
    // The server credits it back: nothing in flight, a probe waits its own time.
    channel(93, new Writer().byte(93).u32(0).u32(320_000));
    expect(conn.inFlightBytes()).toBe(0);
    let b: boolean | null = null;
    conn.probe(1000).then(ok => { b = ok; });
    await vi.advanceTimersByTimeAsync(1000);
    expect(b).toBe(false);
  });

  it("a closed channel's uncredited bytes aren't in flight", () => {
    const { conn } = liveConnection();
    const c: any = { closed: true, unacked: 5000 };
    (conn as any).channels.set(3, c);
    expect(conn.inFlightBytes()).toBe(0);
    c.closed = false;
    expect(conn.inFlightBytes()).toBe(5000);
  });

  it('a dropped connection settles its probes as dead, and its owner hears why', async () => {
    const { conn, closed } = liveConnection();
    const a = conn.probe(10_000);
    conn.drop('gone');
    expect(await a).toBe(false);
    expect(conn.isOpen).toBe(false);
    expect(closed().code).toBe('dead');
  });
});

describe('a request on a link that stopped answering', () => {
  it('probes after a few seconds, drops the connection when nothing answers, and says the link was lost', async () => {
    vi.useFakeTimers();
    const { conn, sent } = liveConnection();
    const p = controlRequest(conn, 'GET', '/preferences', { timeoutMs: 30_000 }).catch(e => e);
    await vi.advanceTimersByTimeAsync(LIVENESS_MS - 1);
    expect(sent).toEqual([OPEN]);
    await vi.advanceTimersByTimeAsync(1);
    expect(sent).toEqual([OPEN, GLOBAL]);
    await vi.advanceTimersByTimeAsync(PROBE_TIMEOUT_MS);
    const err = await p;
    expect(err).toBeInstanceOf(ControlError);
    expect(err.lost).toBe(true);
    expect(lostConnection(err)).toBe(true);
    expect(conn.isOpen).toBe(false);
  });

  it('a slow answer on a live link is waited for: the probe is answered, the connection kept', async () => {
    vi.useFakeTimers();
    const { conn, sent, dispatch, channel } = liveConnection();
    const p = controlRequest(conn, 'GET', '/slow', { timeoutMs: 30_000 });
    channel(CONFIRM, new Writer().byte(CONFIRM).u32(0).u32(7).u32(1 << 20).u32(32768));
    await vi.advanceTimersByTimeAsync(0);
    channel(SUCCESS, new Writer().byte(SUCCESS).u32(0));
    await vi.advanceTimersByTimeAsync(LIVENESS_MS);
    expect(sent.filter(t => t === GLOBAL)).toHaveLength(1);
    dispatch(new Uint8Array([OK]));
    await vi.advanceTimersByTimeAsync(PROBE_TIMEOUT_MS + 5000);
    expect(conn.isOpen).toBe(true);
    const body = new TextEncoder().encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}');
    channel(DATA, new Writer().byte(DATA).u32(0).string(body));
    const r = await p;
    expect(r.status).toBe(200);
  });

  it('a timeout or a refusal is not a lost link', () => {
    expect(lostConnection(new ControlError('request timed out: GET /x'))).toBe(false);
    expect(lostConnection(new ControlError('nope', 500))).toBe(false);
    expect(lostConnection({ code: 'timeout' })).toBe(false);
    expect(lostConnection({ code: 'dead' })).toBe(true);
  });
});
