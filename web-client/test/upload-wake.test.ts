import { describe, expect, it } from 'vitest';
import { waking, WAKE_TIMEOUT_S, linkTrouble } from '../src/core/remote/upload';
import { replaceGuestFile, writeGuestFile } from '../src/core/remote/chunkedWrite';
import { ControlError } from '../src/core/control/http';
import { FileExplorerModel } from '../src/features/machines/fileModel';
import { uploadTooltip } from '../src/features/machines/uploadText';
import { stageIntoDrops, DROP_DIR } from '../src/features/stage/chat/stageFiles';
import { bytesToB64 } from '../src/features/machines/util';

// "A copy should … wake one up if it was off and the user uploads a file":
// each copy's ops carry `"wake": true` until one is answered (the host
// boots an off or suspended workspace, then runs it). Never a cleanup,
// never a later piece: a workspace the user stops mid-copy stays stopped.

const noWait = { sleep: async () => {} };
const sizeOf = (op: any) => (op.offset ?? 0) + Buffer.from(op.data ?? '', 'base64').length;
const notRunning = () => new ControlError('VM not running: Clock', 409);
const flush = async () => { for (let i = 0; i < 40; i++) await new Promise(r => setTimeout(r, 0)); };

describe('waking', () => {
  it('the first op wakes, with 600 s for the boot; once answered, the rest go as they are', async () => {
    const sent: { op: any; t?: number }[] = [];
    const ops = waking(async (op: any, t?: number) => { sent.push({ op, t }); return {}; });
    await ops({ op: 'space', path: '/d' });
    await ops({ op: 'write', path: '/d/f', append: true, offset: 3 }, 180);
    expect(sent).toEqual([
      { op: { op: 'space', path: '/d', wake: true }, t: WAKE_TIMEOUT_S },
      { op: { op: 'write', path: '/d/f', append: true, offset: 3 }, t: 180 },
    ]);
  });

  it('never on remove (a cleanup boots nothing)', async () => {
    const sent: any[] = [];
    const ops = waking(async (op: any) => { sent.push(op); return {}; });
    await ops({ op: 'remove', path: '/d/f' });
    await ops({ op: 'mkdir', path: '/d' });
    expect(sent).toEqual([{ op: 'remove', path: '/d/f' }, { op: 'mkdir', path: '/d', wake: true }]);
  });

  it('link trouble isn\'t an answer: the op sent again still wakes; a refusal is one', async () => {
    let n = 0;
    const sent: any[] = [];
    const ops = waking(async (op: any) => {
      sent.push(op);
      if (n++ === 0) throw new ControlError('connection lost', 0);
      if (n === 2) throw new ControlError("[Errno 13] Permission denied: '/d'", 409);
      return {};
    });
    await expect(ops({ op: 'mkdir', path: '/d' })).rejects.toThrow(/connection lost/);
    await expect(ops({ op: 'mkdir', path: '/d' })).rejects.toThrow(/Permission/);
    await ops({ op: 'mkdir', path: '/e' });
    expect(sent.map(o => !!o.wake)).toEqual([true, true, false]);
  });

  it('"Starting the workspace…" while the first is out', async () => {
    const seen: boolean[] = [];
    let answer!: () => void;
    const ops = waking((op: Record<string, unknown>) => op.op === 'remove' ? Promise.resolve({}) : new Promise<unknown>(r => { answer = () => r({}); }), on => seen.push(on));
    const p = ops({ op: 'write', path: '/d/f', append: false, data: '' });
    expect(seen).toEqual([true]);
    answer(); await p;
    expect(seen).toEqual([true, false]);
    await ops({ op: 'remove', path: '/d/f' });
    expect(seen).toEqual([true, false]);
  });

  it('an older host\'s "VM not running" is not link trouble: no endless retry', () => {
    expect(linkTrouble(notRunning())).toBe(false);
  });
});

describe('a copy into a workspace that is off', () => {
  it('only its first piece wakes it; later pieces and the rename don\'t', async () => {
    const sent: any[] = [];
    const files = new Map<string, number>();
    const ops = waking(async (op: any) => {
      sent.push(op);
      if (op.op === 'write') { const n = sizeOf(op); files.set(op.path, n); return { size: n }; }
      if (op.op === 'rename') { files.set(op.to ?? op.dest, files.get(op.path)!); files.delete(op.path); }
      return {};
    });
    await replaceGuestFile(() => new Blob([new Uint8Array(10)]), '/d/f', 4, ops, bytesToB64, undefined, noWait);
    expect(sent.map(o => `${o.op}${o.wake ? '+wake' : ''}`)).toEqual(['write+wake', 'write', 'write', 'rename']);
  });

  it('the user stops the workspace mid-copy: it isn\'t started again, the copy fails, nothing woke it', async () => {
    const sent: any[] = [];
    let running = false, writes = 0;
    const ops = waking(async (op: any) => {
      sent.push(op);
      if (op.wake) running = true;
      if (!running) throw notRunning();
      if (op.op === 'write' && ++writes === 2) running = false;      // stopped by the user meanwhile
      return op.op === 'write' ? { size: sizeOf(op) } : {};
    });
    await expect(writeGuestFile(new Blob([new Uint8Array(12)]), '/d/f', 4, ops, bytesToB64, undefined, false, noWait))
      .rejects.toThrow(/VM not running/);
    expect(running).toBe(false);
    expect(sent.filter(o => o.wake).length).toBe(1);                 // only the first write
    expect(sent.filter(o => o.op === 'write').length).toBe(3);       // the third was refused, not sent again
    expect(sent.at(-1)).toEqual({ op: 'remove', path: '/d/f' });     // the cleanup, without wake
  });
});

describe('a drop on the Files pane of a VM that is off', () => {
  function setup(answer?: Promise<void>) {
    const sent: { op: any; t?: number }[] = [];
    const ws = { id: 'w', state: 'off' };
    const host: any = {
      target: { id: 'hw' },
      state: { workspaces: [ws], vms: [] },
      guestExec: async () => { throw new Error('VM not running: w'); },
      guestFileOp: async (_: string, op: any, t?: number) => {
        sent.push({ op, t });
        if (op.op === 'list') return { offline: true, entries: [{ name: 'a.txt', dir: false, size: 1, mtime: 0 }] };
        if (op.wake) { await answer; ws.state = 'running'; }
        return op.op === 'write' ? { size: sizeOf(op) } : {};
      },
    };
    const m = new FileExplorerModel(host);
    m.setLocation('w', '/r', null);
    return { m, sent };
  }

  it('is taken, starts the VM ("Starting the workspace…" until then), and lands', async () => {
    let boot!: () => void;
    const { m, sent } = setup(new Promise(r => { boot = r; }));
    await flush();
    expect(m.offline).toBe('disk');
    expect(m.canReceive).toBe(true);
    const [job] = m.receive([{ name: 'n.bin', isDir: false, file: new File(['hello'], 'n.bin') }]);
    expect(job).toBeDefined();
    await flush();
    expect(uploadTooltip(job)).toBe('Starting the workspace…');
    const first = sent.find(s => s.op.op === 'write')!;
    expect(first.op.wake).toBe(true);
    expect(first.t).toBe(WAKE_TIMEOUT_S);
    expect(first.op.offline).toBeUndefined();                   // a copy goes to the guest, never to the disk
    boot();
    expect((await job.done).phase).toBe('done');
    expect(sent.filter(s => s.op.wake).length).toBe(1);
    m.dispose();
  });

  it('30 files in one drop: once answered, none wakes it again — stopped during copy 5, copies 6 to 30 fail, it stays off', async () => {
    const sent: any[] = [];
    let running = false, written = 0;
    const ws = { id: 'w', state: 'off' };
    const host: any = {
      target: { id: 'h30' }, state: { workspaces: [ws], vms: [] },
      guestExec: async () => { throw new Error('VM not running: w'); },
      guestFileOp: async (_: string, op: any) => {
        if (op.op === 'list') return { offline: true, entries: [] };
        sent.push(op);
        if (op.wake) { running = true; ws.state = 'running'; }
        if (!running) throw notRunning();
        if (op.op === 'write' && ++written === 5) { running = false; ws.state = 'off'; }   // the user stops it in copy 5
        return op.op === 'write' ? { size: sizeOf(op) } : {};
      },
    };
    const m = new FileExplorerModel(host);
    m.setLocation('w', '/r', null);
    await flush();
    const files = Array.from({ length: 30 }, (_, i) => ({ name: `f${String(i).padStart(2, '0')}.bin`, isDir: false, file: new File(['ab'], `f${i}.bin`) }));
    const jobs = m.receive(files);
    const ends = await Promise.all(jobs.map(j => j.done));
    expect(running).toBe(false);
    // `wake` only on the first two (side by side, before the first answer).
    expect(sent.map(o => !!o.wake).lastIndexOf(true)).toBeLessThan(2);
    expect(ends.slice(0, 4).every(s => s.phase === 'done')).toBe(true);
    expect(ends.slice(4).every(s => s.phase === 'failed')).toBe(true);   // copy 5's rename on, all refused
    const wokeBefore = sent.filter(o => o.wake).length;
    for (const j of jobs) j.dismiss();
    // A new drop is a new ask: it wakes it.
    const [again] = m.receive([{ name: 'new.bin', isDir: false, file: new File(['x'], 'new.bin') }]);
    expect((await again.done).phase).toBe('done');
    expect(sent.filter(o => o.wake).length).toBe(wokeBefore + 1);
    expect(running).toBe(true);
    m.dispose();
  });

  it('a VM that is on: no "Starting the workspace…"', async () => {
    const { m } = setup(Promise.resolve());
    await flush();
    let hold!: () => void;
    (m as any).host.state.workspaces[0].state = 'running';
    (m as any).host.guestFileOp = async (_: string, op: any) => { if (op.op === 'write') await new Promise<void>(r => { hold = r; }); return op.op === 'write' ? { size: sizeOf(op) } : {}; };
    const [job] = m.receive([{ name: 'n.bin', isDir: false, file: new File(['hello'], 'n.bin') }]);
    await flush();
    expect(uploadTooltip(job)).not.toMatch(/Starting/);
    hold(); await job.done;
    m.dispose();
  });
});

describe('files ahead of a message, a start or a resume', () => {
  it('the drops folder and each copy wake it; an older host says "VM not running" → notRunning', async () => {
    const sent: any[] = [];
    const host: any = { target: { id: 'hs' }, guestFileOp: async (_: string, op: any) => { sent.push(op); return op.op === 'write' ? { size: sizeOf(op) } : {}; } };
    const r = await stageIntoDrops(host, 'w', [new File(['a'], 'a.txt'), new File(['b'], 'b.txt')], 'start');
    expect(r.failed).toEqual([]);
    expect(sent.filter(o => o.wake).map(o => o.op)).toEqual(['mkdir']);    // one wake for the drop
    expect(sent[0]).toEqual({ op: 'mkdir', path: DROP_DIR, wake: true });

    const old: any = { target: { id: 'ho' }, guestFileOp: async () => { throw notRunning(); } };
    const o = await stageIntoDrops(old, 'w', [new File(['a'], 'a.txt')], 'start');
    expect(o.notRunning).toBe(true);
    expect(o.paths).toEqual([]);
  });

  it('off by the time a copy goes (the folder was there): notRunning too', async () => {
    const host: any = { target: { id: 'hm' }, guestFileOp: async (_: string, op: any) => {
      if (op.op === 'write') throw notRunning();
      return {};
    } };
    const r = await stageIntoDrops(host, 'w', [new File(['a'], 'a.txt')], 'chat');
    expect(r.failed).toEqual(['a.txt']);
    expect(r.notRunning).toBe(true);
  });
});
