import { describe, it, expect } from 'vitest';
import { ControlError } from '../src/core/control/http';
import {
  writePieces, blobSource, streamSource, PieceSizer, linkTrouble, checkSpace, renameRetrying, retryDelayS,
  OldAgentLinkLost, NoRoom, PIECE_START, PIECE_MAX, PIECE_MIN, RETRY_TRIES, opTimeout, type GuestFileOp,
} from '../src/core/remote/upload';
import { replaceGuestFile, writeGuestFile } from '../src/core/remote/chunkedWrite';
import { UploadQueue } from '../src/core/remote/uploadQueue';
import { bytesToB64, b64ToBytes } from '../src/features/machines/util';
import { fitsInRequest, INLINE_FILE_MAX, REQUEST_MAX_BYTES } from '../src/features/stage/chat/stageFiles';

// Large uploads (the Mac's wt/large-uploads rules, so both clients behave
// alike): pieces placed at their offset can be sent again after link
// trouble; an older agent's can't; a stop removes the .part; one queue, two
// copies at a time.

const lost = () => new ControlError('connection lost: POST /vms/a/file', 0, true);

/** The guest file service, new (placed writes, `size` in answers) or old. */
function guest(o: { old?: boolean } = {}) {
  const files = new Map<string, Uint8Array>();
  const log: Record<string, any>[] = [];
  /** Throw before (the request never arrived) or after (the answer was lost) applying. */
  const faults: { at: (op: any, n: number) => boolean; when: 'before' | 'after' }[] = [];
  let n = 0;
  const apply = (op: any): any => {
    switch (op.op) {
      case 'write': {
        const data = b64ToBytes(op.data);
        const cur = files.get(op.path);
        if (!op.append) { files.set(op.path, data); return o.old ? {} : { size: data.length }; }
        if (!cur) throw new ControlError(`[Errno 2] No such file or directory: '${op.path}'`, 409);
        if (!o.old && typeof op.offset === 'number') {
          if (op.offset > cur.length) throw new ControlError('[Errno 22] offset past the end', 409);
          const next = new Uint8Array(Math.max(cur.length, op.offset + data.length));
          next.set(cur); next.set(data, op.offset);
          files.set(op.path, next);
          return { size: next.length };
        }
        const next = new Uint8Array(cur.length + data.length);
        next.set(cur); next.set(data, cur.length);
        files.set(op.path, next);
        return {};
      }
      case 'rename': {
        const cur = files.get(op.path);
        if (!cur) throw new ControlError(`[Errno 2] No such file or directory: '${op.path}'`, 409);
        files.delete(op.path); files.set(op.dest, cur); return {};
      }
      case 'remove': files.delete(op.path); return {};
      case 'space': if (o.old) throw new ControlError('unknown file op: space', 409); return { free: 1e12 };
      default: return {};
    }
  };
  const op: GuestFileOp = async (x, timeout) => {
    const i = n++;
    log.push({ ...x, data: x.data != null ? b64ToBytes(x.data as string).length : undefined, timeout });
    const f = faults.findIndex(f => f.at(x, i));
    const fault = f >= 0 ? faults.splice(f, 1)[0] : null;
    if (fault?.when === 'before') throw lost();
    const r = apply(x);
    if (fault?.when === 'after') throw lost();
    return r;
  };
  return { files, log, faults, op };
}

const bytes = (n: number) => { const b = new Uint8Array(n); for (let i = 0; i < n; i++) b[i] = (i * 7 + 3) & 0xff; return b; };
const writes = (log: Record<string, any>[]) => log.filter(o => o.op === 'write');
const noWait = { sleep: async () => {} };

describe('placed writes: a piece sent again after link trouble lands once', () => {
  it('a lost ANSWER to a later piece: sent again at the same offset, the file is whole', async () => {
    const g = guest();
    const src = bytes(10);
    g.faults.push({ at: (o, i) => o.op === 'write' && i === 2, when: 'after' });   // the 3rd write applied, answer lost
    const waits: boolean[] = [];
    const sent = await writePieces(blobSource(new Blob([src])), '/d/f.part', { fileOp: g.op, encode: bytesToB64, chunk: 4,
      ...noWait, waiting: on => waits.push(on) });
    expect(sent).toBe(10);
    expect(g.files.get('/d/f.part')).toEqual(src);
    expect(writes(g.log).map(w => [w.append, w.offset, w.data])).toEqual([
      [false, undefined, 4], [true, 4, 4], [true, 8, 2], [true, 8, 2],
    ]);
    expect(waits).toEqual([true, false]);
  });

  it('a request that never arrived: sent again, same offset', async () => {
    const g = guest();
    g.faults.push({ at: (o, i) => o.op === 'write' && i === 1, when: 'before' });
    await writePieces(blobSource(new Blob([bytes(9)])), '/p', { fileOp: g.op, encode: bytesToB64, chunk: 4, ...noWait });
    expect(g.files.get('/p')).toEqual(bytes(9));
    expect(writes(g.log).map(w => w.offset)).toEqual([undefined, 4, 4, 8]);
  });

  it('the FIRST write can always be sent again (it truncates)', async () => {
    const g = guest({ old: true });
    g.faults.push({ at: (o, i) => i === 0, when: 'after' });
    await writePieces(blobSource(new Blob([bytes(3)])), '/p', { fileOp: g.op, encode: bytesToB64, chunk: 4, ...noWait });
    expect(g.files.get('/p')).toEqual(bytes(3));
    expect(writes(g.log).map(w => w.append)).toEqual([false, false]);
  });

  it('a stream (a folder archive) resends its piece too: only that piece is held', async () => {
    const g = guest();
    g.faults.push({ at: (o, i) => i === 1, when: 'after' });
    const stream = new Blob([bytes(5), bytes(6)]).stream();
    await writePieces(streamSource(stream), '/t.tgz', { fileOp: g.op, encode: bytesToB64, chunk: 4, ...noWait });
    const want = new Uint8Array(11); want.set(bytes(5)); want.set(bytes(6), 5);
    expect(g.files.get('/t.tgz')).toEqual(want);
  });

  it('a size that disagrees fails (the file changed meanwhile), never stitched', async () => {
    const g = guest();
    const op: GuestFileOp = async (x, t) => { const r: any = await g.op(x, t); return x.append ? { size: 999 } : r; };
    await expect(writePieces(blobSource(new Blob([bytes(8)])), '/p', { fileOp: op, encode: bytesToB64, chunk: 4, ...noWait }))
      .rejects.toThrow(/changed/);
  });
});

describe('an older agent (no `size` in the first answer)', () => {
  it('a lost answer to a later piece is never sent again (it would be doubled): it fails, the partial file goes', async () => {
    const g = guest({ old: true });
    g.faults.push({ at: (o, i) => i === 1, when: 'after' });
    await expect(writeGuestFile(new Blob([bytes(10)]), '/tmp/x', 4, g.op, bytesToB64, undefined, false, noWait))
      .rejects.toBeInstanceOf(OldAgentLinkLost);
    expect(writes(g.log).length).toBe(2);                       // never resent
    expect(writes(g.log).every(w => w.offset === undefined)).toBe(true);
    expect(g.files.has('/tmp/x')).toBe(false);                  // removed
  });

  it('without trouble it appends as before', async () => {
    const g = guest({ old: true });
    await writePieces(blobSource(new Blob([bytes(10)])), '/p', { fileOp: g.op, encode: bytesToB64, chunk: 4 });
    expect(g.files.get('/p')).toEqual(bytes(10));
    expect(writes(g.log).map(w => [w.append, w.offset])).toEqual([[false, undefined], [true, undefined], [true, undefined]]);
  });
});

describe('link trouble vs a refusal', () => {
  it('a guest refusal is never sent again', async () => {
    const g = guest();
    let n = 0;
    const op: GuestFileOp = async (x, t) => {
      if (x.op === 'write' && x.append && n++ === 0) throw new ControlError("[Errno 28] No space left on device: '/d/f'", 409);
      return g.op(x, t);
    };
    await expect(writePieces(blobSource(new Blob([bytes(10)])), '/p', { fileOp: op, encode: bytesToB64, chunk: 4, ...noWait }))
      .rejects.toThrow(/Errno 28/);
    expect(writes(g.log).length).toBe(1);
  });

  it('classifies', () => {
    expect(linkTrouble(lost())).toBe(true);
    expect(linkTrouble(new ControlError('request timed out: POST /x'))).toBe(true);
    expect(linkTrouble(new ControlError('bad gateway', 502))).toBe(true);
    expect(linkTrouble(new ControlError('a server is starting for you', 503))).toBe(true);
    expect(linkTrouble(new ControlError('the guest timed out', 409))).toBe(true);
    expect(linkTrouble(new ControlError("[Errno 13] Permission denied: '/x timed out'", 409))).toBe(false);
    expect(linkTrouble(new ControlError('Permission denied', 409))).toBe(false);
    expect(linkTrouble(Object.assign(new Error('x'), { code: 'dead' }))).toBe(true);
    expect(linkTrouble(new Error('disconnected'))).toBe(true);
    expect(linkTrouble(new DOMException('The requested file could not be read', 'NotReadableError'))).toBe(false);
  });

  it('waits 1, 2, 4, 8, then 15 s, and gives up after 23 resends', async () => {
    const delays: number[] = [];
    let calls = 0;
    const op: GuestFileOp = async () => { calls++; throw lost(); };
    await expect(writePieces(blobSource(new Blob([bytes(3)])), '/p', { fileOp: op, encode: bytesToB64, chunk: 4,
      sleep: async ms => { delays.push(ms / 1000); } })).rejects.toThrow(/connection lost/);
    expect(calls).toBe(RETRY_TRIES + 1);
    expect(delays.slice(0, 6)).toEqual([1, 2, 4, 8, 15, 15]);
    expect(delays.length).toBe(RETRY_TRIES);
    expect(delays.reduce((a, b) => a + b, 0)).toBe(300);         // about 5 minutes
    expect(retryDelayS(40)).toBe(15);
  });

  it('timeouts per op', () => {
    expect([opTimeout('write'), opTimeout('untar'), opTimeout('rename'), opTimeout('remove'), opTimeout('mkdir'), opTimeout('space')])
      .toEqual([180, 3600, 3600, 3600, 30, 30]);
  });
});

describe('piece sizes', () => {
  it('start at 1 MB, double up to 6 MB when quick, halve down to 256 KB when slow', () => {
    const s = new PieceSizer();
    expect(s.size).toBe(PIECE_START);
    s.took(100, s.size); expect(s.size).toBe(2 << 20);
    s.took(100, s.size); expect(s.size).toBe(4 << 20);
    s.took(100, s.size); expect(s.size).toBe(PIECE_MAX);        // capped at 6, not 8
    s.took(3000, s.size); expect(s.size).toBe(PIECE_MAX);       // in between: kept
    for (let i = 0; i < 10; i++) s.took(9000, s.size);
    expect(s.size).toBe(PIECE_MIN);
    s.took(100, 10); expect(s.size).toBe(PIECE_MIN);            // a short last piece says nothing
  });

  it('the writer asks the sizer before each piece', async () => {
    const g = guest();
    let t = 0;
    const sizes: number[] = [];
    const op: GuestFileOp = async (x, tm) => { if (x.op === 'write') { sizes.push(b64ToBytes(x.data as string).length); t += 10; } return g.op(x, tm); };
    await writePieces(blobSource(new Blob([new Uint8Array(20 << 20)])), '/big', { fileOp: op, encode: bytesToB64, now: () => t });
    expect(sizes.slice(0, 4)).toEqual([1 << 20, 2 << 20, 4 << 20, 6 << 20]);
    expect(g.files.get('/big')!.length).toBe(20 << 20);
  });
});

describe('free space, rename', () => {
  it('asks before 64 MB or more; says how much is missing', async () => {
    const asked: string[] = [];
    const op: GuestFileOp = async x => { asked.push(x.op as string); return { free: 70e6 }; };
    await checkSpace(op, '/d', 63 << 20, 'a.bin');
    expect(asked).toEqual([]);
    await expect(checkSpace(op, '/d', 20e9, 'movie.mov')).rejects.toBeInstanceOf(NoRoom);
    await expect(checkSpace(op, '/d', 20e9, 'movie.mov')).rejects.toThrow('Not enough room for “movie.mov”: it needs 20 GB, and the machine has 70 MB free.');
  });

  it('an agent without `space` skips the check', async () => {
    const g = guest({ old: true });
    await expect(checkSpace(g.op, '/d', 1e12, 'x')).resolves.toBeUndefined();
  });

  it('a lost rename answer is asked again; "no such file" then means it had worked', async () => {
    const g = guest();
    g.files.set('/d/.p', bytes(3));
    g.faults.push({ at: x => x.op === 'rename', when: 'after' });
    await renameRetrying(g.op, '/d/.p', '/d/f', noWait);
    expect(g.files.get('/d/f')).toEqual(bytes(3));
    expect(g.log.filter(o => o.op === 'rename').length).toBe(2);
  });

  it('a first rename that finds nothing still fails', async () => {
    const g = guest();
    await expect(renameRetrying(g.op, '/d/.gone', '/d/f', noWait)).rejects.toThrow(/Errno 2/);
  });

  it('replaceGuestFile: resumes, then lands the file in one rename', async () => {
    const g = guest();
    g.files.set('/d/f', bytes(1));
    g.faults.push({ at: (o, i) => o.op === 'write' && i === 1, when: 'after' });
    await replaceGuestFile(() => new Blob([bytes(10)]), '/d/f', 4, g.op, bytesToB64, undefined, noWait);
    expect(g.files.get('/d/f')).toEqual(bytes(10));
    expect([...g.files.keys()]).toEqual(['/d/f']);
  });
});

describe('Stop Copying', () => {
  it('stops after the piece on its way and removes the .part; nothing written after', async () => {
    const g = guest();
    const q = new UploadQueue(2);
    let release!: () => void;
    const gate = new Promise<void>(r => { release = r; });
    const op: GuestFileOp = async (x, t) => { if (x.op === 'write' && x.append) await gate; return g.op(x, t); };
    const job = q.add({
      name: 'f', total: 12, target: { host: 'h', workspaceID: 'w', dest: '/d/f', kind: 'files' },
      run: ctx => replaceGuestFile(() => new Blob([bytes(12)]), '/d/f', 4, op, bytesToB64, s => ctx.progress(s),
                                   { signal: ctx.signal, waiting: ctx.waiting, ...noWait }).then(() => {}),
    });
    await new Promise(r => setTimeout(r, 0));
    expect(job.phase).toBe('copying');
    job.stop();
    expect(job.phase).toBe('stopped');               // at once
    expect(q.jobs).toEqual([]);
    release();
    const end = await job.done;                       // once the piece on its way came back
    expect(end.phase).toBe('stopped');
    expect(g.files.size).toBe(0);                     // the .part is gone, nothing landed
    expect(writes(g.log).length).toBe(2);             // the one on its way; none after
    expect(g.log.at(-1)!.op).toBe('remove');
  });

  it('a stop that comes with the LAST piece: nothing lands, the .part goes', async () => {
    const g = guest();
    g.files.set('/d/f', bytes(2));                     // a file already there stays as it was
    const q = new UploadQueue(2);
    let release!: () => void;
    const gate = new Promise<void>(r => { release = r; });
    const op: GuestFileOp = async (x, t) => { if (x.op === 'write' && x.append) await gate; return g.op(x, t); };
    const job = q.add({
      name: 'f', total: 6, target: { host: 'h', workspaceID: 'w', dest: '/d/f', kind: 'files' },
      run: ctx => replaceGuestFile(() => new Blob([bytes(6)]), '/d/f', 4, op, bytesToB64, undefined,
                                   { signal: ctx.signal, ...noWait }).then(() => {}),
    });
    await new Promise(r => setTimeout(r, 0));
    job.stop();                                        // the 2nd (last) piece is on its way
    release();
    expect((await job.done).phase).toBe('stopped');
    expect(g.log.some(o => o.op === 'rename')).toBe(false);
    expect([...g.files.entries()]).toEqual([['/d/f', bytes(2)]]);
  });

  it('a stop during the wait for the link ends the wait at once', async () => {
    const q = new UploadQueue(2);
    const op: GuestFileOp = async x => { if (x.op === 'write' && x.append) throw lost(); return { size: 4 }; };
    const job = q.add({
      name: 'f', total: 8, target: { host: 'h', workspaceID: 'w', dest: '/d/f', kind: 'files' },
      run: ctx => writeGuestFile(new Blob([bytes(8)]), '/d/f.part', 4, op, bytesToB64, undefined, false,
                                 { signal: ctx.signal, waiting: ctx.waiting }).then(() => {}),
    });
    for (let i = 0; i < 50 && job.phase !== 'waiting'; i++) await new Promise(r => setTimeout(r, 1));
    expect(job.phase).toBe('waiting');
    job.stop();
    expect((await job.done).phase).toBe('stopped');
  });
});

describe('the queue: 30 files, two at a time, in drop order', () => {
  it('never more than two running; each that ends starts the next', async () => {
    const q = new UploadQueue(2);
    const order: number[] = [];
    let running = 0, most = 0;
    const releases: (() => void)[] = [];
    const jobs = Array.from({ length: 30 }, (_, i) => q.add({
      name: `f${i}`, total: 1, target: { host: 'h', workspaceID: 'w', dest: `/d/f${i}`, kind: 'files' },
      run: () => new Promise<void>(r => {
        order.push(i); running++; most = Math.max(most, running);
        releases[i] = () => { running--; r(); };
      }),
    }));
    expect(jobs.filter(j => j.phase === 'copying').length).toBe(2);
    expect(jobs.filter(j => j.phase === 'queued').length).toBe(28);
    for (let i = 0; i < 30; i++) {
      await new Promise(r => setTimeout(r, 0));
      releases[i]();
      await jobs[i].done;
    }
    expect(most).toBe(2);
    expect(order).toEqual(Array.from({ length: 30 }, (_, i) => i));
    expect(q.jobs).toEqual([]);
  });

  it('a queued job stopped never starts; a failure stays until dismissed and frees its place', async () => {
    const q = new UploadQueue(2);
    const started: string[] = [];
    const hold = new Promise<void>(() => {});
    const a = q.add({ name: 'a', total: 1, target: { host: 'h', workspaceID: 'w', dest: '/a', kind: 'files' }, run: async () => { started.push('a'); await hold; } });
    const b = q.add({ name: 'b', total: 1, target: { host: 'h', workspaceID: 'w', dest: '/b', kind: 'files' }, run: async () => { started.push('b'); throw new Error('[Errno 28] No space left on device'); } });
    const c = q.add({ name: 'c', total: 1, target: { host: 'h', workspaceID: 'w', dest: '/c', kind: 'files' }, run: async () => { started.push('c'); } });
    const d = q.add({ name: 'd', total: 1, target: { host: 'h', workspaceID: 'w', dest: '/d', kind: 'files' }, run: async () => { started.push('d'); } });
    c.stop();
    expect((await c.done).phase).toBe('stopped');
    await b.done;
    await d.done;
    expect(started).toEqual(['a', 'b', 'd']);
    expect(b.phase).toBe('failed');
    expect(q.jobs).toEqual([a, b]);                    // the failure stays readable
    b.dismiss();
    expect(q.jobs).toEqual([a]);
  });

  it('a progress step tells the job, not the queue (one row redraws)', async () => {
    const q = new UploadQueue(2);
    let queueHeard = 0, jobHeard = 0;
    q.subscribe(() => queueHeard++);
    let step!: (n: number) => void;
    const job = q.add({ name: 'f', total: 100, target: { host: 'h', workspaceID: 'w', dest: '/f', kind: 'files' },
      run: ctx => new Promise<void>(() => { step = ctx.progress; }) });
    await new Promise(r => setTimeout(r, 0));
    job.subscribe(() => jobHeard++);
    const before = queueHeard;
    for (let i = 1; i <= 10; i++) step(i * 10);
    expect(queueHeard).toBe(before);
    expect(jobHeard).toBe(10);
    expect(job.snapshot().sent).toBe(100);
  });
});

describe('what rides in a start or resume request', () => {
  const f = (n: number, name = 'a.bin') => { const x = new File([], name); Object.defineProperty(x, 'size', { value: n }); return x; };
  it('a file over 8 MB never does; all together within 16 MB', () => {
    expect(fitsInRequest({ message: 'hi' }, [f(INLINE_FILE_MAX)])).toBe(true);
    expect(fitsInRequest({ message: 'hi' }, [f(INLINE_FILE_MAX + 1)])).toBe(false);
    expect(fitsInRequest({ message: 'hi' }, [f(5 << 20), f(5 << 20)])).toBe(true);
    expect(fitsInRequest({ message: 'hi' }, [f(5 << 20), f(5 << 20), f(5 << 20)])).toBe(false);   // 20 MB of base64
    expect(fitsInRequest({ message: 'x'.repeat(REQUEST_MAX_BYTES) }, [f(1)])).toBe(false);
  });
});
