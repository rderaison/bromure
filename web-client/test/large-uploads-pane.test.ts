import { describe, expect, it } from 'vitest';
import { FileExplorerModel, PART_NAME } from '../src/features/machines/fileModel';
import { uploadQueue } from '../src/core/remote/uploadQueue';
import { uploadTooltip, timeLeft, percent } from '../src/features/machines/uploadText';
import { resumeWithFiles, type ResumeIO } from '../src/features/stage/chat/resumeFiles';
import { TOO_BIG_WHILE_OFF, INLINE_FILE_MAX, stageIntoDrops } from '../src/features/stage/chat/stageFiles';

// The Files pane's copies: a row at once for each drop, its staging file
// never shown, on the uploads' own connection, a failure that stays over
// the 4 s refresh until dismissed. And a resume whose files are too big for
// its request.

const b64 = (s: string) => Buffer.from(s, 'latin1').toString('base64');
const PART = '.bromure-0f8e2c1a-1b2c-4d5e-8f90-123456789abc.part';
const LIST = b64(`/r\x03\x02/r\x01fa.txt\0f${PART}\0\x03/r\n`);
const flush = async () => { for (let i = 0; i < 40; i++) await new Promise(r => setTimeout(r, 0)); };

function setup(o: { write?: (op: any) => Promise<any> } = {}) {
  const ops: { op: any; lane?: string }[] = [];
  const host: any = {
    target: { id: 'h1' },
    state: { workspaces: [{ id: 'w', state: 'running' }], vms: [] },
    guestExec: async (_: string, cmd: string) => cmd.includes('status --porcelain') ? '' : LIST,
    guestFileOp: async (_: string, op: any, _t: number, lane?: string) => {
      ops.push({ op, lane });
      if (op.op === 'write' && o.write) return o.write(op);
      return op.op === 'write' ? { size: (op.offset ?? 0) + Buffer.from(op.data, 'base64').length } : {};
    },
  };
  const m = new FileExplorerModel(host);
  m.setLocation('w', '/r', null);
  return { m, ops, host };
}

describe('Files pane copies', () => {
  it('a .bromure-<UUID>.part is never listed', async () => {
    const { m } = setup();
    await flush();
    expect(m.rootNodes.map(n => n.name)).toEqual(['a.txt']);
    expect(PART_NAME.test(PART)).toBe(true);
    expect(PART_NAME.test('.bromure-notes.part')).toBe(false);
    m.dispose();
  });

  it('each dropped file has its row at once (a file already there: its own row), queued ones with a clock', async () => {
    const { m } = setup({ write: () => new Promise(() => {}) });    // never answers
    await flush();
    const f = (n: string) => new File(['x'], n);
    const jobs = m.receive(['a.txt', 'b.bin', 'c.bin', 'd.bin'].map(n => ({ name: n, isDir: false, file: f(n) })));
    expect(jobs.length).toBe(4);
    const names = m.rootNodes.map(n => n.name);
    expect(names).toEqual(['a.txt', 'b.bin', 'c.bin', 'd.bin']);   // a.txt once
    expect(m.rootNodes.every(n => n.upload)).toBe(true);
    expect(m.rootNodes.map(n => n.upload!.phase)).toEqual(['copying', 'copying', 'queued', 'queued']);
    expect(m.uploadCount).toBe(4);
    for (const j of jobs) j.stop();
    expect(m.uploadCount).toBe(0);
    expect(m.rootNodes.map(n => n.name)).toEqual(['a.txt']);
    m.dispose();
  });

  it('copies go on the uploads\' own connection (bulk), every op of them', async () => {
    const { m, ops } = setup();
    await flush();
    ops.length = 0;
    const [job] = m.receive([{ name: 'new.bin', isDir: false, file: new File(['hello'], 'new.bin') }]);
    await job.done;
    expect(job.phase).toBe('done');
    expect(ops.length).toBeGreaterThan(0);
    expect(ops.every(o => o.lane === 'bulk')).toBe(true);
    expect(ops.map(o => o.op.op)).toEqual(['write', 'rename']);
    m.dispose();
  });

  it('a failure stays over the refresh until dismissed', async () => {
    const { m } = setup({ write: async () => { throw Object.assign(new Error("[Errno 13] Permission denied: '/r/x'"), { status: 409 }); } });
    await flush();
    const [job] = m.receive([{ name: 'x.bin', isDir: false, file: new File(['hello'], 'x.bin') }]);
    await job.done;
    await m.refresh();
    await flush();
    const row = m.rootNodes.find(n => n.name === 'x.bin');
    expect(row?.upload?.phase).toBe('failed');
    expect(uploadTooltip(row!.upload!)).toMatch(/Permission denied/);
    job.dismiss();
    expect(m.rootNodes.find(n => n.name === 'x.bin')).toBeUndefined();
    m.dispose();
  });

  it('words: "1.2 GB of 20 GB · 3 min left"', () => {
    const job: any = { name: 'f', target: { isDir: false }, secondsLeft: () => 180 };
    expect(uploadTooltip(job, { phase: 'copying', sent: 1.2e9, total: 20e9 })).toBe('1.2 GB of 20 GB · 3 min left');
    expect(timeLeft(30)).toBe('less than a minute left');
    expect(timeLeft(4800)).toBe('1 h 20 min left');
    expect(percent({ phase: 'copying', sent: 999, total: 1000 })).toBe(99);
    expect(percent({ phase: 'finishing', sent: 1000, total: 1000 })).toBe(99);   // 100 only once it's there
    expect(percent({ phase: 'done', sent: 1000, total: 1000 })).toBe(100);
    expect(percent({ phase: 'copying', sent: 420, total: 1000 })).toBe(42);
  });

  it('no row of another workspace\'s or a chat\'s copies', async () => {
    const { m } = setup();
    await flush();
    const other = uploadQueue.add({ name: 'z', total: 1, target: { host: 'h1', workspaceID: 'OTHER', dest: '/r/z', kind: 'files' }, run: () => new Promise(() => {}) });
    const chat = uploadQueue.add({ name: 'y', total: 1, target: { host: 'h1', workspaceID: 'w', dest: '/r/y', kind: 'chat' }, run: () => new Promise(() => {}) });
    expect(m.rootNodes.map(n => n.name)).toEqual(['a.txt']);
    other.stop(); chat.stop();
    m.dispose();
  });
});

describe('a resume with files too big for its request', () => {
  const big = () => { const f = new File(['x'], 'big.mov'); Object.defineProperty(f, 'size', { value: INLINE_FILE_MAX + 1 }); return f; };
  function composer(running: boolean, stage = async (fs: File[]) => ({ paths: fs.map(f => `/d/0_${f.name}`), failed: [] as string[], stopped: false }),
                    answer: () => any = () => ({ ok: true })) {
    const st = { text: 'look', files: [] as File[], notice: null as string | null, bodies: [] as any[], staged: 0, unstaged: [] as string[] };
    const io: ResumeIO = {
      request: async b => { st.bodies.push(b); return answer(); },
      unstage: p => { st.unstaged.push(...p); },
      setText: f => { st.text = f(st.text); }, setFiles: f => { st.files = f(st.files); },
      setNotice: n => { st.notice = n; }, setResuming: () => {}, refreshSoon: () => {},
      stage: async fs => { st.staged++; return stage(fs); },
    };
    return { st, io };
  }

  it('copied in first, their paths in the message, nothing inline', async () => {
    const f = big();
    const { st, io } = composer(true);
    expect(await resumeWithFiles('look', [f], io)).toBe(true);
    expect(st.bodies).toEqual([{ message: 'look /d/0_big.mov' }]);
  });

  it('the workspace is off: copied ahead all the same (the copy starts it)', async () => {
    const { st, io } = composer(false);
    expect(await resumeWithFiles('look', [big()], io)).toBe(true);
    expect(st.staged).toBe(1);
    expect(st.bodies).toEqual([{ message: 'look /d/0_big.mov' }]);
  });

  it('an older host that can\'t start it ("VM not running"): said so, words and files back, nothing sent', async () => {
    const f = big();
    const { st, io } = composer(false, async () => ({ paths: [], failed: ['big.mov'], stopped: false, reason: 'VM not running: Clock', notRunning: true }));
    expect(await resumeWithFiles('look', [f], io)).toBe(false);
    expect(st.notice).toBe(TOO_BIG_WHILE_OFF);
    expect(st.bodies).toEqual([]);
    expect(st.files).toEqual([f]);
    expect(st.text).toBe('look');
  });

  it('stopped: words and files back, nothing said', async () => {
    const f = big();
    const { st, io } = composer(true, async () => ({ paths: [], failed: [], stopped: true }));
    expect(await resumeWithFiles('look', [f], io)).toBe(false);
    expect(st.notice).toBeNull();
    expect(st.files).toEqual([f]);
    expect(st.bodies).toEqual([]);
  });

  it('a resume the server refused removes the copies; a lost answer keeps them', async () => {
    const refused = composer(true, undefined, () => ({ error: 'no such session' }));
    expect(await resumeWithFiles('look', [big()], refused.io)).toBe(false);
    expect(refused.st.unstaged).toEqual(['/d/0_big.mov']);
    const lost = composer(true, undefined, () => { throw new Error('connection lost'); });
    expect(await resumeWithFiles('look', [big()], lost.io)).toBe(false);
    expect(lost.st.unstaged).toEqual([]);
  });

  it('small files still ride inline', async () => {
    const { st, io } = composer(true);
    expect(await resumeWithFiles('look', [new File(['hi'], 'a.txt', { type: 'text/plain' })], io)).toBe(true);
    expect(st.staged).toBe(0);
    expect(st.bodies[0].attachments[0]).toEqual({ name: 'a.txt', data: 'aGk=', isImage: false });
  });
});

describe("a message's files: all or nothing", () => {
  it('one that fails stops the others (they don\'t copy on), and nothing stays', async () => {
    const writes: Record<string, number> = {}, removed: string[] = [];
    let failNow!: () => void;
    const failed = new Promise<void>(r => { failNow = r; });
    const host: any = {
      target: { id: 'h2' },
      guestFileOp: async (_: string, op: any) => {
        if (op.op === 'remove') { removed.push(op.path); return {}; }
        if (op.op !== 'write') return {};
        const name = op.path.split('_').pop();
        writes[name] = (writes[name] ?? 0) + 1;
        if (name === 'bad.txt') { await failed; throw Object.assign(new Error('[Errno 28] No space left on device'), { status: 409 }); }
        if (writes[name] === 2) failNow();               // the other is under way: now the failure
        await new Promise(r => setTimeout(r, 5));
        return { size: (op.offset ?? 0) + Buffer.from(op.data, 'base64').length };
      },
    };
    const big = new File([new Uint8Array(8 << 20)], 'big.bin');    // 1, 2, 4, then 1 MB pieces
    const r = await stageIntoDrops(host, 'w', [new File(['x'], 'bad.txt'), big], 'chat');
    expect(r.failed).toEqual(['bad.txt']);
    expect(r.paths).toEqual([]);
    expect(writes['big.bin']).toBeLessThan(4);          // stopped, not copied to the end
    expect(removed.some(p => p.endsWith('big.bin'))).toBe(true);
    expect(uploadQueue.jobs.filter(j => j.target.host === 'h2')).toEqual([]);   // nothing left in the list
  });
});
